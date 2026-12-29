// AVDTP signaling and media encoding. No capture in this process. Streaming receives
// packed signed stereo PCM over an inherited local socket only after READY.
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#include <sys/socket.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <poll.h>
#include <sys/event.h>
#include <time.h>
#include <errno.h>
#include <ctype.h>
#include "ldac_a2dp.h"
#include "lhdcv5_enc.h"

typedef NS_ENUM(NSInteger, Codec) { LDAC, LHDC };
enum { Discover=1, Capabilities=2, Configure=3, Reconfigure=5, Open=6, Start=7, Close=8, Suspend=9, Abort=10 };
static const uint16_t psm = 25;
// Exit codes are also consumed by the settings panel and the live sender.
enum { ProbeSuccess=0, ProbeEncoder=1, ProbeArguments=2, ProbeMissing=3, ProbeLink=4,
       ProbeBusy=5, ProbeFormat=6, ProbeRejected=7, ProbeAmbiguous=8, ProbeMTU=9, ProbeSignaling=10, ProbeMedia=11,
       ProbeTimeout=12, ProbeOpenRejected=13, ProbeStartRejected=14, ProbeWriteTimeout=17 };

static NSString *addressPrefix(NSString *uid) {
    if (uid.length < 17) return nil;
    NSString *prefix = [[uid substringToIndex:17].uppercaseString
        stringByReplacingOccurrencesOfString:@":" withString:@"-"];
    if (uid.length > 17 && [uid characterAtIndex:17] != ':' && [uid characterAtIndex:17] != '-') return nil;
    const char *bytes = prefix.UTF8String;
    for (unsigned i = 0; i < 17; ++i) {
        if (i % 3 == 2 ? bytes[i] != '-' : !isxdigit((unsigned char)bytes[i])) return nil;
    }
    return prefix;
}

// An address-bearing HAL UID is authoritative. Never silently fall back to
// another headset's name if the original one has disconnected.
static int findHeadset(NSArray<IOBluetoothDevice *> *devices, NSString *uid, NSString *name,
                       IOBluetoothDevice **result) {
    NSString *address = addressPrefix(uid);
    *result = nil;
    for (IOBluetoothDevice *device in devices) {
        if (!device.isConnected) continue;
        if (address ? ![address isEqual:addressPrefix(device.addressString)] : ![device.name isEqual:name]) continue;
        if (*result) { *result = nil; return ProbeAmbiguous; }
        *result = device;
    }
    return *result ? ProbeSuccess : ProbeMissing;
}
// The local control records are separate from the Bluetooth wire format.
static BOOL framed;
static int nextQuality = -1;
// A rate command occupies a whole chunk header, never any PCM payload.
static uint16_t rateCommand[2];
static uint32_t rtpSequence, rtpClock;
static uint8_t v5Limits;
static BOOL streaming;
static BOOL disconnected;
static int mediaError = ProbeEncoder;
#import "MediaWrites.h"

static int nextBlock(uint8_t *dst, size_t n) {
    double deadline = 0;
    while (n) {
        // The socket usually already has both the chunk header and PCM.
        // Only enter poll when a read would actually block.
        ssize_t got = recv(STDIN_FILENO, dst, n, MSG_DONTWAIT);
        if (got < 0) {
            if (errno == EINTR) continue;
            if (errno != EAGAIN || disconnected) return -1;
            double now = NSProcessInfo.processInfo.systemUptime;
            if (!deadline) deadline = now + 2;
            if (now >= deadline) return -1;
            struct pollfd fd = {STDIN_FILENO, POLLIN, 0};
            int status = poll(&fd,1,10);
            if (status < 0 && errno != EINTR) return -1;
            if (!status) [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.date];
            continue;
        }
        if (got <= 0) return (int)got;
        n -= got;
        dst += got;
    }
    return 1;
}

// Menu PCM records carry two 16-bit fields followed by a 32-bit uptime.
// Rate commands have only the first two fields. Ages use unsigned subtraction
// so the clock can wrap during a long-running session.
typedef struct { uint16_t frames, quality; uint32_t stamp; } PCMHeader;
static uint32_t uptimeMS(void) {
    return (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000);
}
static uint64_t trimmed;
// Age of the oldest retained chunk in this block. A non-full socket
// alone cannot distinguish a fresh block from a stalled producer.
static unsigned pcmAgeMS;

static int readPCM(uint8_t *dst, size_t n) {
    if (!framed) return nextBlock(dst,n);
    static size_t remaining;
    static uint32_t stamp;
    size_t filled = 0;
    uint32_t oldest = 0;
    while (filled < n) {
        if (!remaining) {
            uint16_t header[2];
            int status = nextBlock((uint8_t *)header,sizeof header);
            if (status <= 0) return status;
            if (header[0] & 0x8000) {
                rateCommand[0] = header[0] & 0x7fff;
                rateCommand[1] = header[1];
                return rateCommand[0] ? 0 : -1;
            }
            if (!header[0] || header[0] > 4096) return -1;
            status = nextBlock((uint8_t *)&stamp,sizeof stamp);
            if (status <= 0) return status;
            remaining = (size_t)header[0] * 6;
            if (header[1] != UINT16_MAX) nextQuality = header[1];
        }
        size_t count = MIN(remaining,n-filled);
        int status = nextBlock(dst+filled,count);
        if (status <= 0) return status;
        if (!filled) oldest = stamp;
        remaining -= count;
        filled += count;
        // Do not discard the quality command or break chunk alignment.
        // Keep brief 100–150 ms controller pauses intact. Always trim
        // before the 200 ms producer capacity becomes a long replay.
        uint32_t now = uptimeMS();
        if (now - stamp > 180) {
            trimmed += filled / 6;
            filled = 0;
        } else if (filled == n) pcmAgeMS = now - oldest;
    }
    return 1;
}

static BOOL supportsV5(uint8_t limits, unsigned quality) {
    const unsigned ceiling[] = {1000,400,500,900};
    return quality <= ceiling[(limits >> 4) & 3] && ((limits >> 6) != 3 || quality >= 400);
}

static unsigned rate = 48000, kbps = 400;
static int tier = kLdacQualityABR;
static BOOL adaptiveV5;

static const unsigned v5Levels[] = {256,320,400,480,500,525,550,575,600,625,650,675,700,750,800,825,850,900,1000};

enum { V5LevelCount = sizeof v5Levels / sizeof *v5Levels };

// At 44.1 kHz each 240-sample frame lasts 5.44 ms. Four frames
// fit the 672-byte channel at 240 kbps, but only three fit at 256.
static unsigned v5Level(unsigned index, unsigned hz) {
    return !index && hz == 44100 ? 240 : v5Levels[index];
}

static unsigned bestV5(unsigned hz, uint8_t limits, unsigned payload) {
    for (size_t i = V5LevelCount; i > 0; --i) {
        unsigned candidate = v5Level(i-1,hz);
        uint32_t bytes;
        if (supportsV5(limits,candidate) && !lhdcv5_enc_frame_bytes(hz,candidate,&bytes) &&
            bytes <= payload) return candidate;
    }
    return 0;
}

typedef struct {
    double congested, clear, lastChange, window, probeAfter, lastSample;
    uint32_t clock;
    unsigned depth, paired;
    BOOL promoted;
    // A failed lower tier must not erase the cooldown of a higher one.
    double retryAfter[V5LevelCount];
    unsigned char strikes[V5LevelCount];
} LinkTrend;

// Above this tier two 5 ms frames no longer fit in one media packet.
// Check both the encoder's byte rounding and its nominal bitrate budget.
static unsigned pairedV5(unsigned hz, uint8_t limits, unsigned payload) {
    unsigned samples = hz == 44100 ? 240 : hz / 200;
    unsigned ceiling = (unsigned)((uint64_t)payload * 8 * hz / (2 * samples * 1000));
    for (size_t i = V5LevelCount; i > 0; --i) {
        unsigned candidate = v5Level(i-1,hz);
        uint32_t size;
        if (candidate <= ceiling && supportsV5(limits,candidate) &&
            !lhdcv5_enc_frame_bytes(hz,candidate,&size) && size <= payload/2) return candidate;
    }
    return 0;
}

// A single-frame tier can double packet frequency for just 25 kbps
// more. In adaptive mode, vary the share of single-frame packets instead.
// Budget by audio frames, never by packet count. A pair earns twice the
// difference from the target, a single spends the difference to the peak.
// The encoder applies changes at the next empty packet boundary.
static unsigned v5PacketRate(unsigned target, unsigned pair, unsigned peak,
                             BOOL triples, unsigned *credit) {
    if (!pair || target == pair) return target;
    // A 400 kbps packet normally consumes the same number of slots as
    // 480. Under pressure alternate 3- and 2-frame packets where possible.
    BOOL low = target < pair;
    if (low && !triples) return target;
    unsigned lo = low ? 320 : pair;
    unsigned hi = low ? pair : peak;
    if (target <= lo || target >= hi) return target;
    unsigned cost = (hi - target) * (low ? 2 : 1);
    if (*credit >= cost) {
        *credit -= cost;
        return hi;
    }
    *credit += (target - lo) * (low ? 3 : 2);
    return lo;
}

static LinkTrend afterV5Change(LinkTrend previous, unsigned current, unsigned target, double now) {
    LinkTrend next = {.promoted = target > current};
    memcpy(next.retryAfter,previous.retryAfter,sizeof next.retryAfter);
    memcpy(next.strikes,previous.strikes,sizeof next.strikes);
    if (target >= current) return next;
    next.probeAfter = now + 3;
    // Allow a quick recovery from startup, including 320 -> 400. Once
    // an actual upward probe fails, remember it even below the pair tier.
    if (current > previous.paired || previous.promoted) {
        for (unsigned i=0; i<V5LevelCount; ++i) {
            if (v5Level(i,rate) != current) continue;
            if (now > next.retryAfter[i] + 30) next.strikes[i] = 0;
            unsigned strikes = MIN(next.strikes[i] + 1, 4);
            next.strikes[i] = strikes;
            unsigned base = current > previous.paired ? 15 : 6;
            next.retryAfter[i] = now + MIN(60,base << (strikes-1));
            break;
        }
    }
    return next;
}

// Count real wait time as well as visible queue depth. poll can return
// just before its timeout on every packet without ever setting lastPressure.
static unsigned v5DepthMS(unsigned queuedMS, unsigned ageMS, BOOL pressure) {
    // A partial block can wait for the next 5 ms producer tick.
    unsigned age = ageMS > 6 ? ageMS - 6 : 0;
    if (pressure) return MAX(age,queuedMS);
    return age >= 25 ? age : 0;
}

// Only adaptive mode changes quality. Filter single bursts, back off
// quickly under sustained pressure, and probe upward after a clear window.
static unsigned v5Target(LinkTrend *trend, unsigned current, unsigned queuedMS,
                         double now, uint8_t limits, unsigned payload) {
    if (queuedMS >= 45) {
        if (!trend->congested || queuedMS + 8 < trend->depth) {
            trend->congested = now;
            trend->depth = queuedMS;
        } else if (queuedMS > trend->depth) trend->depth = queuedMS;
    } else trend->congested = 0;
    // Only a continuous clear interval earns an upward probe. A moderate
    // queue can persist without justifying a downgrade.
    if (queuedMS < 25) {
        if (!trend->clear) trend->clear = now;
    } else trend->clear = 0;
    BOOL down = trend->congested && now-trend->congested >= 0.10 && now-trend->lastChange >= 0.4;
    double settle = current < trend->paired ? 1.5 : 3;
    BOOL up = now >= trend->probeAfter && queuedMS < 25 && trend->clear && now-trend->clear >= settle;
    if (!down && !up) return current;
    unsigned target = current;
    for (unsigned i=0; i<V5LevelCount; ++i) {
        unsigned candidate = v5Level(i,rate);
        if ((down && candidate >= current) || (up && candidate <= current)) continue;
        uint32_t size;
        if (!supportsV5(limits,candidate) || lhdcv5_enc_frame_bytes(rate,candidate,&size) || size>payload) continue;
        if (up && now < trend->retryAfter[i]) {
            trend->probeAfter = trend->retryAfter[i];
            return current;
        }
        target = candidate;
        if (up) break;
    }
    trend->congested = trend->clear = 0;
    trend->lastChange = now;
    return target;
}

// At high rates V5 can require two packets per 10 ms. A full socket can
// hide the actual deficit. Compare submitted audio duration to wall time
// and avoid stepping down further while the previous backlog is draining.
static unsigned v5LiveTarget(LinkTrend *trend, unsigned current, unsigned queuedMS,
                             double now, uint32_t clock, unsigned payload) {
    // A multi-second OS write is a discontinuity, not a measurement of
    // sustained throughput. Start a new window without losing probe backoff.
    if (trend->lastSample && now - trend->lastSample > 0.25) {
        trend->window = trend->congested = trend->clear = 0;
        trend->probeAfter = MAX(trend->probeAfter, now + 3);
    }
    trend->lastSample = now;
    if (!trend->window) {
        trend->window = now;
        trend->clock = clock;
        trend->lastChange = now;
        trend->paired = pairedV5(rate,v5Limits,payload);
    }
    const double elapsed = now - trend->window;
    // With less than half of the PCM lifetime left, waiting for another
    // 250 ms window risks dropping audio. Require growing or sustained
    // pressure so a single late wakeup that drains gets no extra penalty.
    if (queuedMS >= 85 && trend->congested && now - trend->congested >= 0.035 &&
        queuedMS + 8 >= trend->depth && now - trend->lastChange >= 0.05) {
        if (payload >= 658 && payload <= 665 && supportsV5(v5Limits,320)) {
            unsigned floorRate = v5Level(0,rate);
            if (current > floorRate && (queuedMS >= 115 || current <= 320)) return floorRate;
            if (current > 320 && current <= trend->paired) return 320;
        }
        if (trend->paired && current > trend->paired) return trend->paired;
    }
    if (elapsed >= 0.10) {
        const double pace = (uint32_t)(clock - trend->clock) / (rate * elapsed);
        // A late individual write can recover. A growing queue AND a large
        // throughput deficit need action before the FIFO has to discard PCM.
        // At 44.1 kHz, a 679-byte channel needs ~184 single-frame
        // packets/s. The PCM socket can stop its producer with only 12–30 ms
        // visible here. Switch to paired frames before the oldest PCM expires.
        if (trend->paired && current > trend->paired && elapsed >= 0.14 &&
            queuedMS >= 12 && pace < 0.76) return trend->paired;
        BOOL urgent = queuedMS >= 45 && pace < 0.70;
        if (urgent || elapsed >= 0.25) {
            trend->window = now;
            trend->clock = clock;
            if (queuedMS >= 25 && pace < 0.93) {
                if (trend->paired && current > trend->paired && (pace < 0.80 || queuedMS >= 45)) return trend->paired;
                // Under moderate pressure back off one tier, then
                // measure again. A single poor window must not skip tiers.
                if (now - trend->lastChange >= 0.4) {
                    for (size_t i=V5LevelCount; i>0; --i) {
                        unsigned candidate = v5Level(i-1,rate);
                        if (candidate < current && supportsV5(v5Limits,candidate)) return candidate;
                    }
                }
            }
            if (pace > 1.02) trend->congested = 0;
        }
    }
    return v5Target(trend,current,queuedMS,now,v5Limits,payload);
}

// Allow one extra short packet to cover scheduling jitter. After a
// longer stall discard that credit instead of bursting into the headset.
static double nextMediaTime(double deadline, double now, unsigned samples, unsigned hz, BOOL behind) {
    double interval = samples / (double)hz;
    double credit = interval < 0.006 && now - deadline <= 0.030 ? 1.0 : 0.25;
    return MAX(deadline,now - credit*interval) + interval / (behind ? 1.15 : 1.05);
}

// A coalesced wakeup can consume much of a 5 ms frame. Use one kernel
// timer per socket stream and recompute the delay after servicing callbacks.
static void waitForPacket(int timer, double deadline) {
    [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.date];
    while (!disconnected) {
        double remaining = deadline - NSProcessInfo.processInfo.systemUptime;
        if (remaining <= 0) return;
        struct kevent change, event;
        EV_SET(&change,1,EVFILT_TIMER,EV_ADD|EV_ONESHOT,NOTE_CRITICAL|NOTE_NSECONDS,
               (intptr_t)(remaining*1e9)+1,NULL);
        int rc = kevent(timer,&change,1,&event,1,NULL);
        if (rc == 1 && !(event.flags & EV_ERROR)) return;
        if (rc < 0 && errno == EINTR) continue;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:remaining]];
        return;
    }
}

static unsigned queuedPCM(void) {
    int bytes = 0;
    return ioctl(STDIN_FILENO,FIONREAD,&bytes) == 0 && bytes > 0 ? (unsigned)bytes / 6 : 0;
}

static uint8_t rateBit(void) {
    switch (rate) {
        case 44100: return 0x20;
        case 48000: return 0x10;
        case 88200: return 0x08;
        case 96000: return 0x04;
        case 192000: return 0x01;
        default: return 0;
    }
}

static BOOL parseProfile(Codec codec, unsigned hz, unsigned quality) {
    rate = hz;
    if (!rateBit()) return NO;
    if (codec == LHDC) {
        adaptiveV5 = quality == 0;
        kbps = adaptiveV5 ? bestV5(rate,0,679-14) : quality;
        return rate != 88200 && kbps >= 320 && kbps <= 1000;
    }
    if (rate == 192000) return NO;
    const unsigned base = (rate == 44100 || rate == 88200) ? 303 : 330;
    if (quality % base || quality > base * 3) return NO;
    tier = quality ? (int)(3 - quality/base) : kLdacQualityABR;
    return YES;
}

static NSData *matchingConfiguration(NSData *caps, Codec codec, uint8_t rates, BOOL checkTier) {
    const uint8_t *p = caps.bytes;
    size_t remain = caps.length;
    uint8_t ldac[] = { 0, 255, 0x2d, 1, 0, 0, 0xaa, 0, rates, 1 };
    uint8_t v5[] = { 0, 255, 0x3a, 5, 0, 0, 0x35, 0x4c, rates, 2, 0x11, 0, 0 };
    while (remain >= 2) {
        uint8_t category = p[0], length = p[1];
        if (length + 2 > remain) return nil;
        remain -= length + 2;
        p += 2;
        if (category == 7 && length >= 10 && (p[8] & rates)) {
            if (codec == LDAC && length == sizeof ldac && !memcmp(p, ldac, 8) && (p[9] & 1)) {
                ldac[8] &= p[8];
                return [NSData dataWithBytes:ldac length:sizeof ldac];
            }
            if (codec == LHDC && length == sizeof v5 && !memcmp(p, v5, 8) &&
                (p[9] & 2) && (p[10] & 0x11) == 0x11) {
                if (checkTier && !adaptiveV5 && !supportsV5(p[9],kbps)) return nil;
                v5[8] &= p[8];
                v5[9] |= p[9] & 0xf0;
                return [NSData dataWithBytes:v5 length:sizeof v5];
            }
        }
        p += length;
    }
    return nil;
}

static NSData *configuration(NSData *caps, Codec codec) {
    return matchingConfiguration(caps,codec,rateBit(),YES);
}

// libldac batches up to 660 bytes of frames, which becomes 673 bytes with
// RTP and the LDAC count. IOBluetooth can expose only 672. Keep frame
// boundaries intact, including across adaptive bitrate changes.
static unsigned ldacPrefix(const uint8_t *data, unsigned length, unsigned capacity, uint8_t *count) {
    unsigned used = 0;
    *count = 0;
    while (used < length) {
        const uint8_t *frame = data + used;
        if (length - used < kLdacFrameHeaderSize || frame[0] != kLdacSyncWord) return 0;
        unsigned size = kLdacFrameHeaderSize + 1 + ((frame[1] & 7) << 6) + (frame[2] >> 2);
        if (size > length - used) return 0;
        if (used + size > capacity) break;
        used += size;
        ++*count;
    }
    return used;
}

// Fixed-size status records on the return half of the local PCM socket.
// A bitrate is the active encoder tier in kbps, not Bluetooth link speed.
static BOOL reportStatus(uint8_t code, unsigned bitrate) {
    uint8_t record[] = {code, (uint8_t)(bitrate >> 8), (uint8_t)bitrate};
    size_t sent = 0;
    while (sent < sizeof record) {
        ssize_t n = write(STDIN_FILENO, record + sent, sizeof record - sent);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        sent += (size_t)n;
    }
    return YES;
}

static BOOL packets(Codec codec, MediaWrites *writer) {
    unsigned outgoing = writer.socket ? writer.socket.mtu : writer.channel.outgoingMTU;
    const unsigned mtu = writer ? MIN(outgoing, PacketCapacity) : 679;
    mediaError = ProbeMTU;
    // Leave room for one full HQ stereo frame and both headers.
    if (mtu < (codec == LDAC ? 330u + 13u : LHDC_MTU_MIN + 14u)) return NO;
    if (codec == LHDC) {
        if (adaptiveV5) kbps = bestV5(rate,v5Limits,mtu-14);
        uint32_t frameSize = 0;
        if (!kbps || lhdcv5_enc_frame_bytes(rate, kbps, &frameSize) || frameSize > mtu-14) return NO;
    }
    mediaError = ProbeEncoder;
    uint8_t pcm[960 * 6] = {0}, packet[1000] = {0x80, 96, 0, 0, 0, 0, 0, 0, 0x4d, 0x42, 0, 1};
    uint8_t batch[kLdacMinL2CAPMTU - kLdacRTPHeaderSize];
    uint32_t block = 0, clock = framed ? rtpClock : 0;
    uint32_t sequence = framed ? rtpSequence : 0;
    const uint32_t firstSequence = sequence, startClock = clock;
    unsigned completed = writer.completed;
    rateCommand[0] = 0;
    char error[256] = {0};
    ldac_a2dp *ldac = NULL;
    lhdcv5_enc_t *v5 = NULL;
    BOOL ok = NO;
    int timer = streaming && writer.socket ? kqueue() : -1;
    if (codec == LDAC) {
        ldac = ldac_a2dp_open(rate, kLdacChannelStereo, tier, sizeof batch, error, sizeof error);
        if (!ldac) goto end;
        block = (uint32_t)ldac_a2dp_frames_per_call(ldac);
    } else {
        v5 = lhdcv5_enc_new(LHDC_VERSION_1);
        // Permit up to four frames at the recovery tier. The encoder
        // still emits a single frame immediately at the highest tiers.
        if (!v5 || lhdcv5_enc_init_encoder(v5, rate, 24, LHDC_QUALITY_LOW0, mtu-14, LHDC_ENC_INTERVAL_20MS) ||
            lhdcv5_enc_set_bitrate_kbps(v5, kbps) ||
            lhdcv5_enc_get_block_size(v5, &block)) goto end;
    }
    if (!block || block > 960) goto end;
    double start = NSProcessInfo.processInfo.systemUptime;
    mediaError = ProbeLink;
    if (streaming && !reportStatus('R',framed && firstSequence ? rate/100 : 0)) goto end;
    unsigned reported = 0;
    BOOL acknowledged = NO, boundary = YES, qualityAck = NO, behind = NO;
    LinkTrend trend = {0};
    const unsigned pair = v5 ? pairedV5(rate,v5Limits,mtu-14) : 0;
    const unsigned peak = v5 ? bestV5(rate,v5Limits,mtu-14) : 0;
    // Limit the 3/2-frame combination to the verified MTU range.
    BOOL triples = mtu >= 672 && mtu <= 679 && supportsV5(v5Limits,320);
    unsigned packetRate = kbps, credit = 0;
    uint64_t lastTrim = 0;
    trimmed = 0;
    double lastTick = start, earliest = start;
    for (uint64_t fed = 0; streaming || fed + block <= rate; fed += block) {
        @autoreleasepool {
            if (streaming) {
                // The public transport must wait for its asynchronous
                // completion before encoding another batch.
                if (writer && boundary && ![writer prepareNextBatchUntil:earliest]) goto end;
                int status = readPCM(pcm, block * 6);
                if (status == 0) break;
                if (status < 0) goto end;
                // Measure remaining PCM, excluding the current block and
                // any expired input consumed while finding fresh samples.
                unsigned queued = framed || ldac ? queuedPCM() : 0;
                if (boundary && nextQuality >= 0) {
                    // Change only between complete encoded batches. Keep the
                    // RTP clock, sequence and both Bluetooth channels alive.
                    unsigned quality = nextQuality;
                    nextQuality = -1;
                    if (ldac) {
                        int previous = tier;
                        ldac_a2dp *replacement = parseProfile(LDAC,rate,quality) ?
                            ldac_a2dp_open(rate,kLdacChannelStereo,tier,sizeof batch,error,sizeof error) : NULL;
                        if (replacement) {
                            ldac_a2dp_close(ldac);
                            ldac = replacement;
                            qualityAck = YES;
                        } else tier = previous;
                    } else {
                        uint32_t size;
                        BOOL automatic = quality == 0;
                        if (automatic) quality = bestV5(rate,v5Limits,mtu-14);
                        if (quality >= 320 && quality <= 1000 && supportsV5(v5Limits,quality) &&
                            !lhdcv5_enc_frame_bytes(rate,quality,&size) && size <= mtu-14 &&
                            !lhdcv5_enc_set_bitrate_kbps(v5,quality)) {
                            packetRate = kbps = quality;
                            credit = 0;
                            adaptiveV5 = automatic;
                            trend = (LinkTrend){0};
                            qualityAck = YES;
                        }
                    }
                    if (!qualityAck && !reportStatus('F',0)) goto end;
                }
                double now = NSProcessInfo.processInfo.systemUptime;
                behind = queued > rate * 2 / 100;
                queued += writer.frames;
                if (ldac && tier == kLdacQualityABR && acknowledged && !qualityAck && now-lastTick <= 0.25) {
                    int depth = (int)(queued / (rate / 100));
                    if (ldac_a2dp_tick_abr(ldac,depth,MIN(0.25,now-lastTick),error,sizeof error)<0) goto end;
                } else if (v5 && adaptiveV5 && acknowledged && boundary && !qualityAck) {
                    // A pending ticket can already be empty while PCM arrives
                    // in chunks. Require a recent socket stall before treating
                    // input jitter as congestion. Public writes use completion.
                    BOOL pressure = !writer.socket || now - writer.lastPressure <= 0.25;
                    unsigned depth = v5DepthMS(queued*1000u/rate,framed ? pcmAgeMS : 0,pressure);
                    if (lastTrim != trimmed) {
                        if (!lastTrim || !trend.lastSample || now - trend.lastSample > 0.05)
                            fprintf(stderr,"Late PCM at %.3fs: %u kbps, %u ms queued, %llu frames discarded in total\n",
                                    now-start,kbps,depth,(unsigned long long)trimmed);
                        lastTrim = trimmed;
                        trend.clear = 0;
                        trend.probeAfter = MAX(trend.probeAfter,now+3);
                    }
                    unsigned target = v5LiveTarget(&trend,kbps,depth,now,clock-writer.frames,mtu-14);
                    // On a fresh link, waiting through every intermediate
                    // tier can exhaust the 180 ms PCM budget. Use three-frame
                    // packets if the socket has stalled and 60 ms is queued.
                    if (!firstSequence && now-start < 1 && writer.socket && triples && depth >= 60 && kbps > 320)
                        target = MIN(target,320u);
                    if (target != kbps) {
                        trend = afterV5Change(trend,kbps,target,now);
                        credit = 0;
                        kbps = target;
                        fprintf(stderr,"Adaptive LHDC V5: %u kbps\n",kbps);
                    }
                    unsigned next = v5PacketRate(kbps,pair,peak,triples,&credit);
                    if (next != packetRate && lhdcv5_enc_set_bitrate_kbps(v5,next)) goto end;
                    packetRate = next;
                }
                lastTick = now;
            }
            boundary = NO;
            size_t frames = 0;
            unsigned bytes = 0, offset = 1, endOffset = 0;
            if (ldac) {
                int n = ldac_a2dp_encode(ldac, pcm, batch, sizeof batch, &frames, error, sizeof error);
                if (n < 0) goto end;
                if (!n) continue;
                if (n <= 1 || !batch[0] || batch[0] > kLdacHeaderFrameCountMask ||
                    frames != batch[0] * (rate > 48000 ? 256u : 128u)) goto end;
                endOffset = (unsigned)n;
            } else {
                uint32_t n = 0, count = 0;
                if (lhdcv5_enc_encode(v5, pcm, block*6, packet+14, mtu-14, &n, &count)) goto end;
                if (!n) continue;
                if (!count || count > 63) goto end;
                packet[12] = count << 2;
                packet[13] = (uint8_t)sequence;
                frames = count * block;
                bytes = n + 14;
            }
            do {
                size_t samples = frames;
                if (ldac) {
                    unsigned n = ldacPrefix(batch + offset, endOffset - offset, mtu - 13, &packet[12]);
                    if (!n || packet[12] > batch[0]) goto end;
                    memcpy(packet + 13, batch + offset, n);
                    offset += n;
                    bytes = 13 + n;
                    samples = packet[12] * (rate > 48000 ? 256u : 128u);
                    if (samples > frames || ((offset == endOffset) != (samples == frames))) goto end;
                }
                if (bytes > mtu || !frames) goto end;
                uint16_t seq = htons((uint16_t)sequence++);
                uint32_t stamp = htonl(clock);
                memcpy(packet+2, &seq, 2);
                memcpy(packet+4, &stamp, 4);
                if (writer) {
                    double now = NSProcessInfo.processInfo.systemUptime;
                    double delay = (streaming ? earliest : start + clock/(double)rate) - now;
                    if (timer >= 0) waitForPacket(timer,earliest);
                    else if (delay > 0) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:delay]];
                    else if (streaming) [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.date];
                    if (disconnected) goto end;
                    if (framed) earliest = nextMediaTime(earliest,NSProcessInfo.processInfo.systemUptime,samples,rate,behind);
                    if (![writer submit:packet length:bytes frames:(unsigned)samples]) goto end;
                }
                clock += samples;
                frames -= samples;
            } while (offset < endOffset);
            boundary = YES;
            if (streaming) {
                unsigned current = ldac ? ldac_a2dp_bitrate_kbps(ldac) : kbps;
                if (!acknowledged || qualityAck || reported != current) {
                    // Never publish a new tier until its media writes complete.
                    if (writer && ![writer drain]) goto end;
                    if (!reportStatus(!acknowledged ? 'S' : qualityAck ? 'Q' : 'B',current)) goto end;
                    reported = current;
                    acknowledged = YES;
                    qualityAck = NO;
                }
            }
        }
    }
    if (writer && (![writer drain] || writer.completed - completed != sequence - firstSequence)) goto end;
    rtpSequence = rateCommand[0] ? sequence : 0;
    rtpClock = rateCommand[0] ? clock : 0;
    if (framed) fprintf(stderr,"Discarded late input: %llu frames\n",(unsigned long long)trimmed);
    ok = streaming ? acknowledged : clock >= rate * 0.94 && clock <= rate && sequence > 0;
    if (writer && streaming) {
        double wall = NSProcessInfo.processInfo.systemUptime - start;
        fprintf(stderr,"Media pacing: %.3fs audio in %.3fs, %.1f%% of realtime\n",
                (clock - startClock)/(double)rate,wall,100.0*(clock-startClock)/(rate*wall));
    }
    fprintf(writer ? stderr : stdout, "%s %s %u Hz %u kbps: %u packets, %u frames, MTU %u\n",
           codec == LDAC ? "LDAC" : "LHDC V5", writer ? "transmit" : "offline",
           rate, ldac ? ldac_a2dp_bitrate_kbps(ldac) : kbps, sequence, clock, mtu);
end:
    if (timer >= 0) close(timer);
    if (writer) fprintf(stderr,"Media writes: completed=%u peak=%u status=0x%08x maxCall=%.2fms maxWait=%.2fms space=%u retries=%u\n",
                         writer.completed,writer.peak,(unsigned)writer.error,writer.longestCall*1000,writer.longestWait*1000,
                         writer.spaceEvents,writer.retries);
    if (writer.error == kIOReturnTimeout) {
        mediaError = ProbeWriteTimeout;
        // The signaling client may spend seconds restoring native audio.
        // Report the failure before the host's general watchdog fires.
        if (streaming) (void)reportStatus('T',0);
    }
    if (ldac) ldac_a2dp_close(ldac);
    if (v5) lhdcv5_enc_free(v5);
    if (!ok) fprintf(stderr, "Encoder or channel failure %s\n", error);
    return ok;
}

@interface Signaling : NSObject <IOBluetoothL2CAPChannelDelegate>
@property(strong) MediaSession *signalSocket;
@property(strong) IOBluetoothL2CAPChannel *channel;
@property(weak) IOBluetoothL2CAPChannel *media;
@property(strong) MediaWrites *writer;
@property(strong) NSData *reply;
@property(strong) IOBluetoothL2CAPChannel *opened;
@property IOReturn openStatus;
@property BOOL opening;
@property double openTimeout;
@property(strong) NSMutableData *partial;
@property uint8_t remaining;
@property uint8_t transaction, command;
@property int requestError;
@end

@implementation Signaling
- (void)l2capChannelQueueSpaceAvailable:(IOBluetoothL2CAPChannel *)channel {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self l2capChannelQueueSpaceAvailable:channel]; });
        return;
    }
    if (channel == self.media) [self.writer spaceAvailable];
}
- (void)l2capChannelWriteComplete:(IOBluetoothL2CAPChannel *)channel refcon:(void *)refcon status:(IOReturn)status {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self l2capChannelWriteComplete:channel refcon:refcon status:status];
        });
        return;
    }
    if (channel == self.media) [self.writer complete:(uintptr_t)refcon status:status];
}
- (void)l2capChannelOpenComplete:(IOBluetoothL2CAPChannel *)channel status:(IOReturn)error {
    if (!self.opening) return;
    self.openStatus = error;
    self.opened = channel;
    self.opening = NO;
}

// Pump the main run loop while IOBluetooth delivers the completion. Retain
// the returned channel until the callback has been matched or timed out.
- (IOReturn)openChannel:(IOBluetoothL2CAPChannel **)result device:(IOBluetoothDevice *)device {
    self.opened = nil;
    self.openStatus = kIOReturnTimeout;
    self.opening = YES;
    IOBluetoothL2CAPChannel *pending = nil;
    IOReturn status = [device openL2CAPChannelAsync:&pending withPSM:psm delegate:self];
    if (!status) {
        if (pending && [pending delegate] != self) [pending setDelegate:self];
        double deadline = NSProcessInfo.processInfo.systemUptime + (self.openTimeout ?: 6);
        while (self.opening && !disconnected && NSProcessInfo.processInfo.systemUptime < deadline) {
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        status = self.openStatus;
        if (!status && (!self.opened || (pending && self.opened != pending))) status = kIOReturnNotOpen;
    }
    self.opening = NO;
    if (!status) *result = self.opened;
    else if (pending) [pending closeChannel];
    self.opened = nil;
    return status;
}
- (void)l2capChannelClosed:(IOBluetoothL2CAPChannel *)channel {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self l2capChannelClosed:channel]; });
        return;
    }
    if (channel == self.channel || channel == self.media) disconnected = YES;
}
- (void)l2capChannelData:(IOBluetoothL2CAPChannel *)channel data:(void *)data length:(size_t)length {
    if (channel == self.channel) [self receiveReply:data length:length];
}
- (void)receiveReply:(const void *)data length:(size_t)length {
    const uint8_t *p = data;
    if (!length || self.reply || (p[0] >> 4) != self.transaction) return;
    uint8_t packetType = (p[0] >> 2) & 3;
    uint8_t message = p[0] & 3;
    if (!message || length > 65535) return;
    if (packetType == 0) {
        if (length >= 2 && p[1] == self.command)
            self.reply = [NSData dataWithBytes:data length:length];
        return;
    }
    // AVDTP Start has the total packet count before the signal identifier.
    // Continue/End have only the common header. Keep one bounded reply.
    if (packetType == 1) {
        if (length < 3 || p[1] < 2 || p[2] != self.command) return;
        self.remaining = p[1] - 1;
        uint8_t header = p[0] & 0xf3;
        self.partial = [NSMutableData dataWithBytes:&header length:1];
        [self.partial appendBytes:p+2 length:length-2];
        return;
    }
    if (!self.remaining || !self.partial) return;
    const uint8_t *first = self.partial.bytes;
    if ((first[0] & 3) != message || (packetType == 3) != (self.remaining == 1) ||
        self.partial.length + length - 1 > 65535) {
        self.partial = nil;
        return;
    }
    [self.partial appendBytes:p+1 length:length-1];
    self.remaining -= 1;
    if (!self.remaining) {
        self.reply = self.partial;
        self.partial = nil;
    }
}
- (NSData *)request:(uint8_t)command bytes:(const void *)body length:(size_t)size {
    self.transaction = (self.transaction + 1) & 15;
    self.command = command;
    self.reply = nil;
    self.partial = nil;
    self.remaining = 0;
    uint8_t packet[64] = {self.transaction << 4, command};
    self.requestError = ProbeLink;
    MediaSession *signal = self.signalSocket;
    if (disconnected || signal.failed || (!self.channel && !signal) || size > sizeof packet - 2) return nil;
    if (size) memcpy(packet+2, body, size);
    if (signal) {
        // One outstanding AVDTP request. Never replay a partially sent command.
        if (send(signal.fd,packet,size+2,MSG_DONTWAIT) != (ssize_t)size+2) return nil;
    } else {
        IOReturn status = [self.channel writeSync:packet length:(UInt16)(size+2)];
        if (status) {
            fprintf(stderr, "AVDTP %u write failed 0x%08x\n", command, (unsigned)status);
            return nil;
        }
    }
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:command == Discover ? 0.85 : 2];
    while (!self.reply && !disconnected && end.timeIntervalSinceNow > 0) {
        NSDate *wake = end;
        if (signal) {
            uint8_t buf[4096];
            ssize_t n = recv(signal.fd,buf,sizeof buf,MSG_DONTWAIT);
            if (signal.failed || !n || (n < 0 && errno != EINTR && errno != EAGAIN)) return nil;
            if (n > 0) {
                [self receiveReply:buf length:(size_t)n];
                continue;
            }
            wake = [NSDate dateWithTimeIntervalSinceNow:0.002];
        }
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:wake];
    }
    if (!self.reply) {
        self.requestError = disconnected ? ProbeLink : ProbeTimeout;
        fprintf(stderr, "AVDTP %u %s\n", command, disconnected ? "disconnected" : "timed out");
        return nil;
    }
    const uint8_t *response = self.reply.bytes;
    if ((response[0] & 3) != 2) {
        switch (command) {
            case Configure: self.requestError = ProbeRejected; break;
            case Open: self.requestError = ProbeOpenRejected; break;
            case Start: self.requestError = ProbeStartRejected; break;
            default: self.requestError = ProbeLink; break;
        }
        fprintf(stderr, "AVDTP %u rejected, error %d\n", command,
                self.reply.length > 2 ? response[self.reply.length-1] : -1);
        return nil;
    }
    self.requestError = ProbeSuccess;
    return [self.reply subdataWithRange:NSMakeRange(2, self.reply.length-2)];
}
- (int)send:(Codec)codec device:(IOBluetoothDevice *)device endpoint:(uint8_t)seid config:(NSData *)selected {
    IOBluetoothL2CAPChannel *media = nil;
    uint8_t body[32] = {seid, 4, 1, 0, 7, (uint8_t)selected.length};
    memcpy(body+6, selected.bytes, selected.length);
    if (![self request:Configure bytes:body length:6+selected.length]) return self.requestError;
    int result;
    if ([self request:Open bytes:&seid length:1]) {
        IOReturn channelStatus = [self openChannel:&media device:device];
        // Some systems return the existing PSM 25 signaling object again.
        // Never write media to that channel, even after an accepted OPEN.
        if (channelStatus || !media || media == self.channel) {
            if (media == self.channel) media = nil;
            fprintf(stderr, "AVDTP media unavailable (PSM 25, status 0x%08x)\n", (unsigned)channelStatus);
            result = ProbeMedia;
        } else {
            self.media = media;
            if (codec == LHDC) v5Limits = ((const uint8_t *)selected.bytes)[9];
            self.writer = [MediaWrites new];
            self.writer.channel = media;
            if ([self request:Start bytes:&seid length:1])
                result = packets(codec, self.writer) ? ProbeSuccess : mediaError;
            else result = self.requestError;
            self.media = nil;
        }
    } else result = self.requestError;
    if (!disconnected) [self request:result == ProbeSuccess ? Close : Abort bytes:&seid length:1];
    [media closeChannel];
    return result;
}
- (int)test:(IOBluetoothDevice *)device codec:(Codec)codec {
    IOBluetoothL2CAPChannel *signal = nil;
    IOReturn channelStatus = [self openChannel:&signal device:device];
    if (channelStatus || !signal) {
        fprintf(stderr, "AVDTP signaling unavailable (PSM 25, status 0x%08x)\n", (unsigned)channelStatus);
        return ProbeSignaling;
    }
    self.channel = signal;
    NSData *endpoints = [self request:Discover bytes:NULL length:0];
    int result = endpoints.length >= 2 ? ProbeFormat : self.requestError ?: ProbeLink;
    BOOL busy = NO;
    const uint8_t *p = endpoints.bytes;
    for (size_t i = 0; i+1 < endpoints.length; i += 2) {
        if ((p[i+1] & 0xf8) != 8 || !(p[i] & 0xfc) || (p[i] & 0xfc) == 0xfc) continue;
        if (p[i] & 2) { busy = YES; continue; }
        uint8_t seid = p[i] & 0xfc;
        NSData *caps = [self request:Capabilities bytes:&seid length:1];
        if (!caps) { result = self.requestError ?: ProbeLink; continue; }
        NSData *selected = configuration(caps, codec);
        if (!selected) continue;
        result = [self send:codec device:device endpoint:seid config:selected];
        if (result == ProbeRejected && self.command == Configure) continue;
        break;
    }
    [signal closeChannel];
    self.channel = nil;
    return result == ProbeFormat && busy ? ProbeBusy : result;
}
@end

static int probeMain(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 1) {
            const uint8_t caps[] = {1,0,7,10,0,255,45,1,0,0,170,0,48,3,7,13,0,255,58,5,0,0,53,76,48,6,17,0,0};
            NSData *d = [NSData dataWithBytes:caps length:sizeof caps];
            if (configuration(d, LDAC).length != 10 || configuration(d, LHDC).length != 13 ||
                configuration([d subdataWithRange:NSMakeRange(0, sizeof caps-1)], LHDC)) return 1;
            return packets(LDAC, nil) && packets(LHDC, nil) ? 0 : 1;
        }
        if (argc == 6 && !strcmp(argv[5], "--stream")) {
            streaming = YES;
            --argc;
            signal(SIGPIPE, SIG_IGN);
        }
        if ((argc != 3 && argc != 5) || (strcmp(argv[2], "ldac") && strcmp(argv[2], "v5"))) return 2;
        Codec codec = !strcmp(argv[2],"v5") ? LHDC : LDAC;
        if (argc == 5 && !parseProfile(codec, atoi(argv[3]), atoi(argv[4]))) return 2;
        NSString *uid = NSProcessInfo.processInfo.environment[@"MIXBLOOM_OUTPUT_UID"];
        if (!uid && !strcmp(argv[1], "--offline")) return packets(codec, nil) ? 0 : 1;
        NSString *name = [NSString stringWithUTF8String:argv[1]];
        IOBluetoothDevice *device = nil;
        int found = findHeadset([IOBluetoothDevice pairedDevices], uid, name, &device);
        if (found) return found;
        return [[Signaling new] test:device codec:codec];
    }
}
