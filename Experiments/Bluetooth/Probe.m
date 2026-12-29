// Public AVDTP experiment. No capture in this process. Streaming receives
// packed signed stereo PCM over an inherited local socket only after READY.
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#include <sys/socket.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <poll.h>
#include <errno.h>
#include <ctype.h>
#include "ldac_a2dp.h"
#include "lhdcv5_enc.h"

typedef NS_ENUM(NSInteger, Codec) { LDAC, LHDC };
enum { Discover=1, Capabilities=2, Configure=3, Open=6, Start=7, Close=8, Abort=10 };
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
// A link has one codec and sample rate. Only its bitrate can change live.
static BOOL framed;
static int nextQuality = -1;
static uint8_t v5Limits;
static BOOL streaming;
static BOOL disconnected;
static int mediaError = ProbeEncoder;
#import "MediaWrites.h"

static int nextBlock(uint8_t *dst, size_t n) {
    double deadline = NSProcessInfo.processInfo.systemUptime + 2;
    while (n) {
        if (disconnected || NSProcessInfo.processInfo.systemUptime > deadline) return -1;
        struct pollfd fd = {STDIN_FILENO, POLLIN, 0};
        int status = poll(&fd, 1, 10);
        if (status < 0 && errno == EINTR) continue;
        if (status < 0) return -1;
        if (!status) {
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.date];
            continue;
        }
        ssize_t got = read(fd.fd, dst, n);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return (int)got;
        n -= got;
        dst += got;
    }
    return 1;
}

// A local PCM chunk carries a frame count and an optional bitrate command.
// Chunk boundaries and encoder block sizes are independent.
static int readPCM(uint8_t *dst, size_t n) {
    if (!framed) return nextBlock(dst,n);
    static size_t remaining;
    while (n) {
        if (!remaining) {
            uint16_t header[2];
            int status = nextBlock((uint8_t *)header,sizeof header);
            if (status <= 0) return status;
            if (!header[0] || header[0] > 4096) return -1;
            remaining = (size_t)header[0] * 6;
            if (header[1] != UINT16_MAX) nextQuality = header[1];
        }
        size_t count = MIN(remaining,n);
        int status = nextBlock(dst,count);
        if (status <= 0) return status;
        dst += count;
        remaining -= count;
        n -= count;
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

typedef struct { double congested, clear, lastChange; } LinkTrend;

// Only adaptive mode changes quality. Filter single bursts, back off
// quickly under sustained pressure, and probe upward after a clear window.
static unsigned v5Target(LinkTrend *trend, unsigned current, unsigned queuedMS,
                         double now, uint8_t limits, unsigned payload) {
    const unsigned levels[] = {256,320,400,500,600,700,800,900,1000};
    if (queuedMS >= 45) {
        if (!trend->congested) trend->congested = now;
    } else trend->congested = 0;
    if (queuedMS < 15) {
        if (!trend->clear) trend->clear = now;
    } else trend->clear = 0;
    BOOL down = trend->congested && now-trend->congested >= 0.10 && now-trend->lastChange >= 0.4;
    BOOL up = trend->clear && now-trend->clear >= 8;
    if (!down && !up) return current;
    unsigned target = current;
    for (unsigned i=0; i<sizeof levels/sizeof *levels; ++i) {
        unsigned candidate = levels[i];
        if ((down && candidate >= current) || (up && candidate <= current)) continue;
        uint32_t size;
        if (!supportsV5(limits,candidate) || lhdcv5_enc_frame_bytes(rate,candidate,&size) || size>payload) continue;
        target = candidate;
        if (up) break;
    }
    trend->congested = trend->clear = 0;
    trend->lastChange = now;
    return target;
}

static unsigned queuedPCM(void) {
    int bytes = 0;
    return ioctl(STDIN_FILENO,FIONREAD,&bytes) == 0 && bytes > 0 ? (unsigned)bytes / 6 : 0;
}

// A partially written or encoded packet is never discarded. When a live
// stream is already badly late, trim only unencoded input at block boundaries.
static unsigned staleBlocks(unsigned queued, unsigned hz, unsigned block) {
    return queued > hz * 3 / 10 ? (queued - hz / 10) / block : 0;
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
        kbps = adaptiveV5 ? 400 : quality;
        return rate != 88200 && kbps >= 320 && kbps <= 1000;
    }
    if (rate == 192000) return NO;
    const unsigned base = (rate == 44100 || rate == 88200) ? 303 : 330;
    if (quality % base || quality > base * 3) return NO;
    tier = quality ? (int)(3 - quality/base) : kLdacQualityABR;
    return YES;
}

static NSData *configuration(NSData *caps, Codec codec) {
    const uint8_t *p = caps.bytes;
    size_t remain = caps.length;
    const uint8_t ldac[] = { 0, 255, 0x2d, 1, 0, 0, 0xaa, 0, rateBit(), 1 };
    uint8_t v5[] = { 0, 255, 0x3a, 5, 0, 0, 0x35, 0x4c, rateBit(), 2, 0x11, 0, 0 };
    while (remain >= 2) {
        uint8_t category = p[0], length = p[1];
        if (length + 2 > remain) return nil;
        remain -= length + 2;
        p += 2;
        if (category == 7 && length >= 10 && (p[8] & rateBit())) {
            if (codec == LDAC && length == sizeof ldac && !memcmp(p, ldac, 8) && (p[9] & 1))
                return [NSData dataWithBytes:ldac length:sizeof ldac];
            if (codec == LHDC && length == sizeof v5 && !memcmp(p, v5, 8) &&
                (p[9] & 2) && (p[10] & 0x11) == 0x11) {
                if (!supportsV5(p[9],kbps)) return nil;
                v5[9] |= p[9] & 0xf0;
                return [NSData dataWithBytes:v5 length:sizeof v5];
            }
        }
        p += length;
    }
    return nil;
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

static BOOL packets(Codec codec, IOBluetoothL2CAPChannel *channel, MediaWrites *writer) {
    writer.channel = channel;
    const unsigned mtu = channel ? MIN(channel.outgoingMTU, 1000) : 679;
    mediaError = ProbeMTU;
    // Leave room for one full HQ stereo frame and both headers.
    if (mtu < (codec == LDAC ? 330u + 13u : LHDC_MTU_MIN + 14u)) return NO;
    if (codec == LHDC) {
        uint32_t frameSize = 0;
        if (lhdcv5_enc_frame_bytes(rate, kbps, &frameSize) || frameSize > mtu-14) return NO;
    }
    mediaError = ProbeEncoder;
    uint8_t pcm[960 * 6] = {0}, packet[1000] = {0x80, 96, 0, 0, 0, 0, 0, 0, 0x4d, 0x42, 0, 1};
    uint8_t batch[kLdacMinL2CAPMTU - kLdacRTPHeaderSize];
    uint32_t block = 0, clock = 0;
    uint32_t sequence = 0;
    char error[256] = {0};
    ldac_a2dp *ldac = NULL;
    lhdcv5_enc_t *v5 = NULL;
    BOOL ok = NO;
    if (codec == LDAC) {
        ldac = ldac_a2dp_open(rate, kLdacChannelStereo, tier, sizeof batch, error, sizeof error);
        if (!ldac) goto end;
        block = (uint32_t)ldac_a2dp_frames_per_call(ldac);
    } else {
        v5 = lhdcv5_enc_new(LHDC_VERSION_1);
        if (!v5 || lhdcv5_enc_init_encoder(v5, rate, 24, LHDC_QUALITY_LOW0, mtu-14, 10) ||
            lhdcv5_enc_set_bitrate_kbps(v5, kbps) ||
            lhdcv5_enc_get_block_size(v5, &block)) goto end;
    }
    if (!block || block > 960) goto end;
    double start = NSProcessInfo.processInfo.systemUptime;
    mediaError = ProbeLink;
    if (streaming && !reportStatus('R',0)) goto end;
    unsigned reported = 0;
    BOOL acknowledged = NO, boundary = YES, qualityAck = NO;
    LinkTrend trend = {0};
    uint64_t trimmed = 0;
    double lastTick = start, earliest = start;
    for (uint64_t fed = 0; streaming || fed + block <= rate; fed += block) {
        @autoreleasepool {
            if (streaming) {
                unsigned queued = framed || ldac ? queuedPCM() : 0;
                if (framed && boundary) {
                    unsigned skip = staleBlocks(queued,rate,block);
                    for (unsigned i=0; i<skip; ++i) {
                        if (readPCM(pcm,block*6) <= 0) goto end;
                        trimmed += block;
                    }
                }
                int status = readPCM(pcm, block * 6);
                if (status == 0) break;
                if (status < 0) goto end;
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
                        if (automatic) quality = 400;
                        if (quality >= 320 && quality <= 1000 && supportsV5(v5Limits,quality) &&
                            !lhdcv5_enc_frame_bytes(rate,quality,&size) && size <= mtu-14 &&
                            !lhdcv5_enc_set_bitrate_kbps(v5,quality)) {
                            kbps = quality;
                            adaptiveV5 = automatic;
                            trend = (LinkTrend){0};
                            qualityAck = YES;
                        }
                    }
                    if (!qualityAck && !reportStatus('F',0)) goto end;
                }
                double now = NSProcessInfo.processInfo.systemUptime;
                queued += writer.frames;
                if (ldac && tier == kLdacQualityABR) {
                    int depth = (int)(queued / (rate / 100));
                    if (ldac_a2dp_tick_abr(ldac,depth,MIN(0.25,now-lastTick),error,sizeof error)<0) goto end;
                } else if (v5 && adaptiveV5 && boundary && !qualityAck) {
                    unsigned target = v5Target(&trend,kbps,queued*1000u/rate,now,v5Limits,mtu-14);
                    if (target != kbps && !lhdcv5_enc_set_bitrate_kbps(v5,target)) {
                        kbps = target;
                        fprintf(stderr,"Adaptive LHDC V5: %u kbps\n",kbps);
                    }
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
                if (channel) {
                    double now = NSProcessInfo.processInfo.systemUptime;
                    double delay = (streaming ? earliest : start + clock/(double)rate) - now;
                    if (delay > 0) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:delay]];
                    else if (streaming) [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.date];
                    if (disconnected) goto end;
                    // Limit catch-up bursts without altering the samples or RTP timestamps.
                    if (framed) earliest = MAX(now,earliest) + samples / (rate * 1.15);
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
                    if (channel && ![writer drain]) goto end;
                    if (!reportStatus(!acknowledged ? 'S' : qualityAck ? 'Q' : 'B',current)) goto end;
                    reported = current;
                    acknowledged = YES;
                    qualityAck = NO;
                }
            }
        }
    }
    if (channel && (![writer drain] || writer.completed != sequence)) goto end;
    if (framed) fprintf(stderr,"Discarded late input: %llu frames\n",(unsigned long long)trimmed);
    ok = streaming ? acknowledged : clock >= rate * 0.94 && clock <= rate && sequence > 0;
    fprintf(channel ? stderr : stdout, "%s %s %u Hz %u kbps: %u packets, %u frames, MTU %u\n",
           codec == LDAC ? "LDAC" : "LHDC V5", channel ? "transmit" : "offline",
           rate, ldac ? ldac_a2dp_bitrate_kbps(ldac) : kbps, sequence, clock, mtu);
end:
    if (channel) fprintf(stderr,"Media writes: completed=%u peak=%u status=0x%08x maxCall=%.2fms maxWait=%.2fms\n",
                         writer.completed,writer.peak,(unsigned)writer.error,writer.longestCall*1000,writer.longestWait*1000);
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
    if (channel == self.channel || channel == self.media) disconnected = YES;
}
- (void)l2capChannelData:(IOBluetoothL2CAPChannel *)channel data:(void *)data length:(size_t)length {
    const uint8_t *p = data;
    if (channel != self.channel || !length || self.reply || (p[0] >> 4) != self.transaction) return;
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
    if (disconnected || !self.channel || size > sizeof packet - 2) return nil;
    if (size) memcpy(packet+2, body, size);
    IOReturn status = [self.channel writeSync:packet length:(UInt16)(size+2)];
    if (status) {
        fprintf(stderr, "AVDTP %u write failed 0x%08x\n", command, (unsigned)status);
        return nil;
    }
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:command == Discover ? 0.85 : 2];
    while (!self.reply && !disconnected && end.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:end];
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
            self.writer = [MediaWrites new];
            if ([self request:Start bytes:&seid length:1])
                result = packets(codec, media, self.writer) ? ProbeSuccess : mediaError;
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

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 1) {
            const uint8_t caps[] = {1,0,7,10,0,255,45,1,0,0,170,0,48,3,7,13,0,255,58,5,0,0,53,76,48,6,17,0,0};
            NSData *d = [NSData dataWithBytes:caps length:sizeof caps];
            if (configuration(d, LDAC).length != 10 || configuration(d, LHDC).length != 13 ||
                configuration([d subdataWithRange:NSMakeRange(0, sizeof caps-1)], LHDC)) return 1;
            return packets(LDAC, nil, nil) && packets(LHDC, nil, nil) ? 0 : 1;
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
        if (!uid && !strcmp(argv[1], "--offline")) return packets(codec, nil, nil) ? 0 : 1;
        NSString *name = [NSString stringWithUTF8String:argv[1]];
        IOBluetoothDevice *device = nil;
        int found = findHeadset([IOBluetoothDevice pairedDevices], uid, name, &device);
        if (found) return found;
        return [[Signaling new] test:device codec:codec];
    }
}
