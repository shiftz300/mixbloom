// Public AVDTP experiment. No capture in this process. Streaming receives
// packed signed stereo PCM over an inherited local socket only after READY.
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#include <sys/socket.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <poll.h>
#include <errno.h>
#include "ldac_a2dp.h"
#include "lhdcv5_enc.h"

typedef NS_ENUM(NSInteger, Codec) { LDAC, LHDC };
enum { Discover=1, Capabilities=2, Configure=3, Open=6, Start=7, Close=8, Abort=10 };
static const uint16_t psm = 25;
// One immutable profile per probe process. The output device's format is never written.
static BOOL streaming;
static BOOL disconnected;

static int nextBlock(uint8_t *dst, size_t n) {
    double deadline = NSProcessInfo.processInfo.systemUptime + 2;
    while (n) {
        if (disconnected || NSProcessInfo.processInfo.systemUptime > deadline) return -1;
        struct pollfd fd = {STDIN_FILENO, POLLIN, 0};
        int status = poll(&fd, 1, 10);
        if (status < 0 && errno == EINTR) continue;
        if (status < 0) return -1;
        if (!status) continue;
        ssize_t got = read(fd.fd, dst, n);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return (int)got;
        n -= got;
        dst += got;
    }
    return 1;
}

static unsigned rate = 48000, kbps = 400;
static int tier = kLdacQualityABR;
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
        kbps = quality;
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
                const unsigned ceiling[] = {1000, 400, 500, 900};
                if (kbps > ceiling[(p[9] >> 4) & 3] || ((p[9] >> 6) == 3 && kbps < 400)) return nil;
                v5[9] |= p[9] & 0xf0;
                return [NSData dataWithBytes:v5 length:sizeof v5];
            }
        }
        p += length;
    }
    return nil;
}

static BOOL packets(Codec codec, IOBluetoothL2CAPChannel *channel) {
    const unsigned mtu = channel ? MIN(channel.outgoingMTU, 1000) : 679;
    if (mtu < 679) return NO;
    uint8_t pcm[960 * 6] = {0}, packet[1000] = {0x80, 96, 0, 0, 0, 0, 0, 0, 0x4d, 0x42, 0, 1};
    uint32_t block = 0, clock = 0;
    uint16_t sequence = 0;
    char error[256] = {0};
    ldac_a2dp *ldac = NULL;
    lhdcv5_enc_t *v5 = NULL;
    BOOL ok = NO;
    if (codec == LDAC) {
        ldac = ldac_a2dp_open(rate, kLdacChannelStereo, tier, mtu-12, error, sizeof error);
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
    if (streaming && write(STDIN_FILENO, "R", 1) != 1) goto end;
    BOOL acknowledged = NO;
    for (uint64_t fed = 0; streaming || fed + block <= rate; fed += block) {
        @autoreleasepool {
            if (streaming) {
                int status = nextBlock(pcm, block * 6);
                if (status == 0) break;
                if (status < 0) goto end;
                if (ldac && tier == kLdacQualityABR) {
                    int bytesWaiting = 0;
                    if (ioctl(STDIN_FILENO, FIONREAD, &bytesWaiting) == 0)
                        ldac_a2dp_set_queue_depth(ldac, bytesWaiting / (int)(rate * 6 / 100));
                }
            }
            size_t frames = 0;
            unsigned bytes = 0;
            if (ldac) {
                int n = ldac_a2dp_encode(ldac, pcm, packet+12, mtu-12, &frames, error, sizeof error);
                if (n < 0) goto end;
                if (!n) continue;
                bytes = 12 + n;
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
            if (bytes > mtu || !frames) goto end;
            uint16_t seq = htons(sequence++);
            uint32_t stamp = htonl(clock);
            memcpy(packet+2, &seq, 2);
            memcpy(packet+4, &stamp, 4);
            if (channel) {
                double delay = streaming ? 0 : start + clock / (double)rate - NSProcessInfo.processInfo.systemUptime;
                if (streaming) [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.date];
                if (disconnected) goto end;
                if (delay > 0) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:delay]];
                if ([channel writeSync:packet length:(UInt16)bytes]) goto end;
            }
            clock += frames;
            if (streaming && !acknowledged) {
                if (write(STDIN_FILENO, "S", 1) != 1) goto end;
                acknowledged = YES;
            }
        }
    }
    ok = streaming ? acknowledged : clock >= rate * 0.94 && clock <= rate && sequence > 0;
    printf("%s %s %u Hz %u kbps: %u packets, %u frames, MTU %u\n",
           codec == LDAC ? "LDAC" : "LHDC V5", channel ? "transmit" : "offline",
           rate, ldac ? ldac_a2dp_bitrate_kbps(ldac) : kbps, sequence, clock, mtu);
end:
    if (ldac) ldac_a2dp_close(ldac);
    if (v5) lhdcv5_enc_free(v5);
    if (!ok) fprintf(stderr, "Encoder or channel failure %s\n", error);
    return ok;
}

@interface Signaling : NSObject <IOBluetoothL2CAPChannelDelegate>
@property(strong) IOBluetoothL2CAPChannel *channel;
@property(strong) NSData *reply;
@property uint8_t transaction, command;
@end

@implementation Signaling
- (void)l2capChannelClosed:(IOBluetoothL2CAPChannel *)channel { disconnected = YES; }
- (void)l2capChannelData:(IOBluetoothL2CAPChannel *)channel data:(void *)data length:(size_t)length {
    const uint8_t *p = data;
    if (channel != self.channel || length < 2 || (p[0] & 12)) return;
    if ((p[0] >> 4) == self.transaction && p[1] == self.command && (p[0] & 3))
        self.reply = [NSData dataWithBytes:data length:length];
}
- (NSData *)request:(uint8_t)command bytes:(const void *)body length:(size_t)size {
    self.transaction = (self.transaction + 1) & 15;
    self.command = command;
    self.reply = nil;
    uint8_t packet[64] = {self.transaction << 4, command};
    if (size > sizeof packet - 2) return nil;
    if (size) memcpy(packet+2, body, size);
    if ([self.channel writeSync:packet length:(UInt16)(size+2)]) return nil;
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:2];
    while (!self.reply && end.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:end];
    if (!self.reply || (((const uint8_t *)self.reply.bytes)[0] & 3) != 2) return nil;
    return [self.reply subdataWithRange:NSMakeRange(2, self.reply.length-2)];
}
- (BOOL)test:(IOBluetoothDevice *)device codec:(Codec)codec {
    IOBluetoothL2CAPChannel *signal = nil, *media = nil;
    if ([device openL2CAPChannelSync:&signal withPSM:psm delegate:self]) return NO;
    self.channel = signal;
    BOOL result = NO;
    NSData *endpoints = [self request:Discover bytes:NULL length:0];
    const uint8_t *p = endpoints.bytes;
    for (size_t i = 0; i+1 < endpoints.length; i += 2) {
        if ((p[i] & 2) || (p[i+1] & 0xf8) != 8) continue; // idle audio sink
        uint8_t seid = p[i] & 0xfc;
        NSData *caps = [self request:Capabilities bytes:&seid length:1];
        NSData *selected = configuration(caps, codec);
        if (!selected) continue;
        uint8_t body[32] = {seid, 4, 1, 0, 7, (uint8_t)selected.length};
        memcpy(body+6, selected.bytes, selected.length);
        if (![self request:Configure bytes:body length:6+selected.length]) continue;
        if ([self request:Open bytes:&seid length:1] &&
            ![device openL2CAPChannelSync:&media withPSM:psm delegate:self] &&
            [self request:Start bytes:&seid length:1]) result = packets(codec, media);
        [self request:result ? Close : Abort bytes:&seid length:1];
        [media closeChannel];
        break;
    }
    [signal closeChannel];
    self.channel = nil;
    return result;
}
@end

int main(int argc, const char *argv[]) {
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
        if (!strcmp(argv[1], "--offline")) return packets(codec, nil) ? 0 : 1;
        NSString *name = [NSString stringWithUTF8String:argv[1]];
        NSMutableArray *matches = [NSMutableArray array];
        for (IOBluetoothDevice *d in [IOBluetoothDevice pairedDevices])
            if (d.isConnected && [d.name isEqualToString:name]) [matches addObject:d];
        if (matches.count != 1) { fprintf(stderr, "Specify one connected, paired headset.\n"); return 3; }
        BOOL ok = [[Signaling new] test:matches.firstObject codec:codec];
        if (!ok) fprintf(stderr, "No usable idle endpoint or signaling failed. macOS retains control.\n");
        return ok ? 0 : 4;
    }
}
