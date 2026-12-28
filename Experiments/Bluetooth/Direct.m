// The menu and the silent diagnostic share the same AVDTP state machine.
// stdin is the app's duplex PCM socket. A second, private socket pairs
// the signaling client with the media client before the link comes up.
#define main probeMain
#import "Probe.m"
#undef main
#include <fcntl.h>
#import <CoreAudio/CoreAudio.h>

@interface ConnectionListener : NSObject
@end
@implementation ConnectionListener
- (void)connectionComplete:(IOBluetoothDevice *)device status:(IOReturn)status {
    if (status) fprintf(stderr,"Media client link error 0x%08x\n",(unsigned)status);
}
@end

static double now(void) { return NSProcessInfo.processInfo.systemUptime; }
static void waitFor(double interval) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:interval]];
}
static AudioObjectID deviceForName(NSString *name, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectID ids[256] = {0};
    UInt32 bytes = sizeof(ids);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &bytes, ids)) return 0;
    AudioObjectID match = 0;
    for (unsigned i = 0; i < bytes / sizeof(*ids); i++) {
        AudioObjectPropertyAddress streams = { kAudioDevicePropertyStreams, scope, 0 };
        UInt32 available = 0;
        if (AudioObjectGetPropertyDataSize(ids[i], &streams, 0, NULL, &available) || !available) continue;
        AudioObjectPropertyAddress key = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, 0 };
        CFStringRef value = NULL;
        UInt32 size = sizeof(value);
        if (AudioObjectGetPropertyData(ids[i], &key, 0, NULL, &size, &value) || !value) continue;
        if (![CFBridgingRelease(value) isEqual:name]) continue;
        if (match) return 0;
        match = ids[i];
    }
    return match;
}
static AudioObjectID current(UInt32 selector) {
    AudioObjectPropertyAddress a = {selector, kAudioObjectPropertyScopeGlobal, 0};
    AudioObjectID device = 0;
    UInt32 size = sizeof(device);
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, &device);
    return device;
}

static BOOL runningMic(NSString *name) {
    AudioObjectID mic = deviceForName(name, kAudioObjectPropertyScopeInput);
    if (!mic) return NO;
    AudioObjectPropertyAddress a = {kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 active = 0, size = sizeof(active);
    return AudioObjectGetPropertyData(mic, &a, 0, NULL, &size, &active) || active;
}

static void restoreDefault(UInt32 selector, AudioObjectID original, AudioObjectID oldHeadset,
                           AudioObjectID fallback, AudioObjectID newHeadset) {
    if (!original || !newHeadset) return;
    AudioObjectID target = original == oldHeadset ? newHeadset : original;
    AudioObjectID active = current(selector);
    if (active == target || active != (original == oldHeadset ? fallback : newHeadset)) return;
    AudioObjectPropertyAddress a = {selector, kAudioObjectPropertyScopeGlobal, 0};
    OSStatus status = AudioObjectSetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, sizeof(target), &target);
    fprintf(stderr, "Restore default status=%d\n",status);
}

static BOOL cancelled(void) {
    if (!streaming) return NO;
    char byte;
    ssize_t n = recv(STDIN_FILENO, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
    return n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR);
}

// Keep dispatching Bluetooth callbacks while waiting for the other client.
static int nextCode(int fd, double timeout) {
    double end = now() + timeout;
    while (now() < end && !disconnected) {
        uint8_t code;
        ssize_t n = recv(fd, &code, 1, MSG_DONTWAIT);
        if (n == 1) return code;
        if (!n || (errno != EAGAIN && errno != EINTR)) break;
        @autoreleasepool { waitFor(0.008); }
    }
    return -1;
}

static int runMedia(IOBluetoothDevice *device, Codec codec) {
    Signaling *session = [Signaling new];
    session.openTimeout = 2;
    IOBluetoothL2CAPChannel *channel = nil;
    [device openConnection];
    IOReturn status = [session openChannel:&channel device:device];
    fprintf(stderr,"Media status=0x%08x MTU=%u\n", (unsigned)status,channel.outgoingMTU);
    if (status || !channel) return ProbeMedia;
    session.media = channel;
    session.writer = [MediaWrites new];
    int result = ProbeLink;
    if (write(STDOUT_FILENO,"R",1)==1 && nextCode(STDOUT_FILENO,4)=='S') {
        result = packets(codec,channel,session.writer) ? ProbeSuccess : mediaError;
        char code = result ? (char)result : 'D';
        if (write(STDOUT_FILENO,&code,1)==1) nextCode(STDOUT_FILENO,3);
    }
    [channel closeChannel];
    return result;
}

static NSTask *child;
static int control = -1;
static BOOL prepare(IOBluetoothDevice *device, Codec codec, unsigned quality) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return NO;
    control = pair[0];
    fcntl(control, F_SETFD, FD_CLOEXEC);
    NSFileHandle *other = [[NSFileHandle alloc] initWithFileDescriptor:pair[1] closeOnDealloc:YES];
    child = [NSTask new];
    child.executableURL = NSBundle.mainBundle.executableURL;
    child.arguments = @[@"--media-wait", codec == LHDC ? @"v5" : @"ldac",
                        @(rate).stringValue, @(quality).stringValue, streaming ? @"live" : @"silent"];
    child.environment = @{@"MIXBLOOM_OUTPUT_UID":device.addressString};
    child.standardInput = NSFileHandle.fileHandleWithStandardInput;
    child.standardOutput = other;
    BOOL ok = [child launchAndReturnError:nil];
    [other closeFile];
    return ok && nextCode(control,2)=='I';
}

static void endMedia(void) {
    if (control >= 0) { close(control); control = -1; }
    double deadline = now()+1;
    while (child.running && now()<deadline) waitFor(0.02);
    if (child.running) [child terminate];
    child = nil;
}

static int splitSend(Signaling *session, uint8_t seid, NSData *config) {
    uint8_t body[32] = {seid,4,1,0,7,(uint8_t)config.length};
    memcpy(body+6,config.bytes,config.length);
    if (![session request:Configure bytes:body length:6+config.length]) return session.requestError;
    int result = ProbeMedia;
    uint8_t openCommand[] = {'O', ((const uint8_t *)config.bytes)[9]};
    if (![session request:Open bytes:&seid length:1]) result = session.requestError;
    else if (!cancelled() && write(control,openCommand,2)==2 && nextCode(control,7)=='R') {
        if (![session request:Start bytes:&seid length:1]) result = session.requestError;
        else if (write(control,"S",1)==1) {
            puts("Start accepted");
            int code = nextCode(control,streaming ? DBL_MAX : 4);
            result = code == 'D' ? ProbeSuccess : code > 0 ? code : ProbeLink;
        }
    }
    if (!disconnected) [session request:result == ProbeSuccess ? Close : Abort bytes:&seid length:1];
    return result;
}

static int attempt(IOBluetoothDevice *device, Codec codec) {
    Signaling *session = [Signaling new];
    session.openTimeout = 2;
    IOBluetoothL2CAPChannel *channel = nil;
    double start = now();
    IOReturn status = [session openChannel:&channel device:device];
    printf("Signal status=0x%08x elapsed=%.3f\n",(unsigned)status, now()-start);
    if (status || !channel) return ProbeSignaling;
    session.channel = channel;
    NSData *endpoints = [session request:Discover bytes:NULL length:0];
    if (!endpoints && session.requestError == ProbeTimeout && !cancelled())
        endpoints = [session request:Discover bytes:NULL length:0];
    printf("Discover: %zu endpoint(s)\n",endpoints.length/2);
    const uint8_t *p = endpoints.bytes;
    int result = endpoints.length ? ProbeFormat : session.requestError ?: ProbeLink;
    for (unsigned i=0; i+1<endpoints.length && now()-start < 12 && !cancelled(); i+=2) {
        uint8_t seid = p[i] & 0xfc;
        if (!seid || seid == 0xfc || (p[i+1] & 0xf8) != 8) continue;
        NSData *caps = [session request:Capabilities bytes:&seid length:1];
        if (!caps) { result = session.requestError; break; }
        NSData *match = configuration(caps, codec);
        if (!match) continue;
        if (p[i] & 2) { result = ProbeBusy; continue; }
        // Let the system finish its initial HFP/AVRCP requests before OPEN.
        while (!disconnected && !cancelled() && now()-start < 2.25) waitFor(0.025);
        result = disconnected || cancelled() ? ProbeLink : splitSend(session,seid,match);
        break;
    }
    session.channel = nil;
    [channel closeChannel];
    return result;
}

// Wait for both the HAL device and the underlying ACL to disappear.
static BOOL releaseLink(IOBluetoothDevice *device, NSString *name) {
    if (runningMic(name)) return NO;
    if (device.isConnected && [device closeConnection]) return NO;
    double end = now()+6;
    while ((device.isConnected || deviceForName(name,kAudioObjectPropertyScopeOutput)) && now()<end)
        waitFor(0.05);
    waitFor(0.1);
    return !device.isConnected && !deviceForName(name,kAudioObjectPropertyScopeOutput);
}

// Only the HAL stereo endpoint confirms a usable native audio connection.
// The ACL and the hands-free endpoint may still be up on their own.
static AudioObjectID waitForStereo(NSString *name, double timeout, BOOL interruptible) {
    double deadline = now()+timeout;
    while (now()<deadline && !(interruptible && cancelled())) {
        AudioObjectID speaker = deviceForName(name,kAudioObjectPropertyScopeOutput);
        if (speaker) return speaker;
        waitFor(0.05);
    }
    return 0;
}

// Both IOBluetooth clients must witness link establishment. Once macOS has
// published A2DP, release its profiles and open the signaling channel in
// the interval between HAL removal and the underlying link going down.
static BOOL handoffLink(IOBluetoothDevice *device, NSString *name) {
    if (!waitForStereo(name,3.0,YES)) return NO;
    waitFor(0.3);
    if (cancelled() || runningMic(name) || [device closeConnection]) return NO;
    double deadline = now()+1.2;
    while (device.isConnected && now()<deadline && !cancelled()) {
        if (!deviceForName(name,kAudioObjectPropertyScopeOutput)) return YES;
        waitFor(0.01);
    }
    return NO;
}

static void restoreStereo(IOBluetoothDevice *device, NSString *name) {
    // macOS may already be opening A2DP after CLOSE. Don't cancel that
    // negotiation just because the HAL device hasn't appeared yet.
    if (device.isConnected && waitForStereo(name,2.0,NO)) return;
    if (device.isConnected) {
        if (runningMic(name)) return;
        releaseLink(device,name);
    }
    if (!device.isConnected) {
        waitFor(0.45);
        [device openConnection];
    }
    waitForStereo(name,10,NO);
}

static int direct(NSString *name, Codec codec, unsigned quality, BOOL restoreOnly, BOOL inspect) {
    IOBluetoothDevice *device = nil;
    NSString *uid = NSProcessInfo.processInfo.environment[@"MIXBLOOM_OUTPUT_UID"];
    int match = findHeadset([IOBluetoothDevice pairedDevices], uid, name, &device);
    if (match) return match;
    AudioObjectID speaker = deviceForName(name,kAudioObjectPropertyScopeOutput);
    AudioObjectID mic = deviceForName(name,kAudioObjectPropertyScopeInput);
    UInt32 output = current(kAudioHardwarePropertyDefaultOutputDevice);
    UInt32 input = current(kAudioHardwarePropertyDefaultInputDevice);
    UInt32 effects = current(kAudioHardwarePropertyDefaultSystemOutputDevice);
    if (runningMic(name)) return 16;
    if ((!speaker && !restoreOnly) || !output || !input) return ProbeBusy;
    if (inspect || (restoreOnly && speaker)) return ProbeSuccess;
    if (!streaming && (speaker == output || (speaker && speaker == effects) || mic == input))
        return ProbeBusy;
    if (cancelled()) return ProbeLink;

    UInt32 fallbackOutput=0, fallbackEffects=0, fallbackInput=0;
    int result = ProbeBusy;
    for (unsigned round=0; round<3 && !cancelled(); ++round) {
        if (!releaseLink(device,name)) break;
        if (!round) {
            fallbackOutput = current(kAudioHardwarePropertyDefaultOutputDevice);
            fallbackEffects = current(kAudioHardwarePropertyDefaultSystemOutputDevice);
            fallbackInput = current(kAudioHardwarePropertyDefaultInputDevice);
        }
        if (restoreOnly || cancelled()) { result = ProbeSuccess; break; }
        disconnected = NO;
        // isConnected can become true before the controller has finished
        // setting up the link. Don't open PSM 25 on the first ACL event.
        BOOL warm = prepare(device,codec,quality);
        [device openConnection];
        // If a headset cannot retain the ACL during handoff, leave one
        // final attempt using the original newly established link.
        BOOL handoff = round < 2 && warm && device.isConnected && handoffLink(device,name);
        if (runningMic(name)) result = 16;
        else if (warm && device.isConnected && !cancelled()) {
            printf("HAL handoff=%d\n",handoff);
            result = attempt(device,codec);
        } else result = ProbeSignaling;
        endMedia();
        printf("Attempt %u: %d\n",round+1,result);
        if (result != ProbeSignaling && result != ProbeMedia && result != ProbeTimeout && result != ProbeBusy) break;
        if (round < 2) waitFor(0.25 + 0.2*round);
    }
    restoreStereo(device,name);
    waitFor(0.55);
    AudioObjectID restored = deviceForName(name,kAudioObjectPropertyScopeOutput);
    restoreDefault(kAudioHardwarePropertyDefaultOutputDevice,output,speaker,fallbackOutput,restored);
    restoreDefault(kAudioHardwarePropertyDefaultSystemOutputDevice,effects,speaker,fallbackEffects,restored);
    restoreDefault(kAudioHardwarePropertyDefaultInputDevice,input,mic,fallbackInput,deviceForName(name,kAudioObjectPropertyScopeInput));
    printf("Stereo restored=%d result=%d\n",!!restored,result);
    return restored ? result : 15;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        setbuf(stdout,NULL);
        signal(SIGPIPE,SIG_IGN);
        if (argc==6 && !strcmp(argv[1],"--media-wait")) {
            NSString *uid = NSProcessInfo.processInfo.environment[@"MIXBLOOM_OUTPUT_UID"];
            if (!addressPrefix(uid)) return ProbeArguments;
            Codec codec = !strcmp(argv[2],"v5") ? LHDC : LDAC;
            streaming = !strcmp(argv[5],"live");
            if (!parseProfile(codec,atoi(argv[3]),atoi(argv[4]))) return ProbeArguments;
            IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:uid];
            if (!device || device.isConnected) return ProbeMissing;
            ConnectionListener *listener __attribute__((objc_precise_lifetime)) = [ConnectionListener new];
            IOReturn start = [device openConnection:listener];
            if ((start && !device.isConnected) || write(STDOUT_FILENO,"I",1)!=1 || nextCode(STDOUT_FILENO,25)!='O') return ProbeLink;
            int limits = nextCode(STDOUT_FILENO,1);
            if (limits < 0) return ProbeLink;
            v5Limits = (uint8_t)limits;
            framed = streaming;
            return runMedia(device,codec);
        }
        if (argc==6 && !strcmp(argv[5],"--direct")) {
            Codec codec = !strcmp(argv[2],"v5") ? LHDC : LDAC;
            unsigned quality = atoi(argv[4]);
            if ((strcmp(argv[2],"v5") && strcmp(argv[2],"ldac")) ||
                !parseProfile(codec,atoi(argv[3]),quality)) return ProbeArguments;
            streaming = YES;
            return direct([NSString stringWithUTF8String:argv[1]],codec,quality,NO,NO);
        }
#ifdef MIXBLOOM_DIAGNOSTIC
        if (argc==3 && (!strcmp(argv[1],"--ldac") || !strcmp(argv[1],"--once") ||
                        !strcmp(argv[1],"--inspect") || !strcmp(argv[1],"--restore"))) {
            Codec codec = !strcmp(argv[1],"--ldac") ? LDAC : LHDC;
            unsigned quality = codec == LDAC ? 0 : 400;
            parseProfile(codec,44100,quality);
            return direct([NSString stringWithUTF8String:argv[2]],codec,quality,
                          !strcmp(argv[1],"--restore"),!strcmp(argv[1],"--inspect"));
        }
#endif
        return probeMain(argc,argv);
    }
}
