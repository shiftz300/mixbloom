// The menu and the silent diagnostic share the same AVDTP state machine.
// stdin is the app's duplex PCM socket. A second, private socket pairs
// the signaling client with the media client before the link comes up.
#import "Probe.m"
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

// A codec change needs a different AVDTP endpoint. Keep the signaling
// session open while replacing the encoder and its media channel.
enum { SwitchCodec = 18, CodecChangeFlag = 0x4000 };

static Codec alternateCodec(Codec codec) { return codec == LHDC ? LDAC : LHDC; }

// Drain all old writes before negotiating. The same media client and
// L2CAP channel survive a successful SUSPEND / RECONFIGURE / START.
static int encodeStream(Codec codec, MediaWrites *writer) {
    for (;;) {
        if (!packets(codec,writer)) return mediaError;
        if (!rateCommand[0]) return ProbeSuccess;
        if (rateCommand[0] & CodecChangeFlag) {
            if (writer) return SwitchCodec;
            codec = alternateCodec(codec);
            rateCommand[0] &= ~CodecChangeFlag;
            rtpClock = rtpSequence = 0;
        }
        if (!parseProfile(codec,rateCommand[0]*100,rateCommand[1])) return ProbeArguments;
        if (writer) {
            uint8_t request[5] = {'H'};
            memcpy(request+1,rateCommand,sizeof rateCommand);
            if (write(STDOUT_FILENO,request,sizeof request) != sizeof request ||
                nextCode(STDOUT_FILENO,6) != 'S') return ProbeRejected;
        }
    }
}

static int runMedia(IOBluetoothDevice *device, Codec codec, BOOL useSocket) {
    Signaling *session = [Signaling new];
    session.openTimeout = 2;
    session.writer = [MediaWrites new];
    IOBluetoothL2CAPChannel *channel __attribute__((objc_precise_lifetime)) = nil;
    MediaSession *socket = [MediaSession new];
    if (useSocket && [socket lookup:device] && !cancelled()) {
        if ([socket open]) {
            session.writer.socket = socket;
            fprintf(stderr,"Classic media MTU=%u\n",socket.mtu);
        } else if (!socket.rejected) {
            // An ambiguous open can still complete. Abort this negotiation
            // before opening another media channel on the same PSM.
            [socket invalidate];
            return ProbeMedia;
        }
    }
    if (!session.writer.socket) {
        [socket invalidate];
        if (cancelled()) return ProbeLink;
        [device openConnection];
        IOReturn status = [session openChannel:&channel device:device];
        fprintf(stderr,"IOBluetooth media status=0x%08x MTU=%u\n",(unsigned)status,channel.outgoingMTU);
        if (status || !channel) return ProbeMedia;
        session.media = channel;
        session.writer.channel = channel;
    }
    int result = ProbeLink;
    if (write(STDOUT_FILENO,"R",1)==1 && nextCode(STDOUT_FILENO,4)=='S') {
        // A streaming helper has no windows. Keep its packet timers responsive
        // without preventing sleep or changing the system's audio policy.
        id activity = [NSProcessInfo.processInfo beginActivityWithOptions:
            NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical
            reason:@"Bluetooth audio playback"];
        result = encodeStream(codec,session.writer);
        [NSProcessInfo.processInfo endActivity:activity];
        uint8_t reply[5] = {result ? (uint8_t)result : 'D'};
        size_t size = 1;
        if (result == SwitchCodec) {
            memcpy(reply+1,rateCommand,sizeof rateCommand);
            size += sizeof rateCommand;
        }
        if (write(STDOUT_FILENO,reply,size)==(ssize_t)size) nextCode(STDOUT_FILENO,3);
    }
    [socket invalidate];
    [session.writer closeMedia];
    return result;
}

static NSTask *child;
static int control = -1;
static BOOL prepare(IOBluetoothDevice *device, Codec codec, unsigned quality, BOOL useSocket) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return NO;
    control = pair[0];
    fcntl(control, F_SETFD, FD_CLOEXEC);
    NSFileHandle *other = [[NSFileHandle alloc] initWithFileDescriptor:pair[1] closeOnDealloc:YES];
    child = [NSTask new];
    child.executableURL = NSBundle.mainBundle.executableURL;
    child.arguments = @[@"--media-wait", codec == LHDC ? @"v5" : @"ldac",
                        @(rate).stringValue, @(quality).stringValue, streaming ? @"live" : @"silent",
                        useSocket ? @"classic" : @"public"];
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

static int awaitMedia(Signaling *session, uint8_t seid, NSData *caps, Codec codec) {
    for (;;) {
        int code = nextCode(control,streaming ? DBL_MAX : 4);
        if (code != 'H' && code != SwitchCodec) return code == 'D' ? ProbeSuccess : code > 0 ? code : ProbeLink;
        uint16_t command[2];
        for (unsigned i=0; i<sizeof command; ++i) {
            int byte = nextCode(control,1);
            if (byte < 0) return ProbeLink;
            ((uint8_t *)command)[i] = byte;
        }
        if (code == SwitchCodec) {
            if (!(command[0] & CodecChangeFlag)) return ProbeArguments;
            command[0] &= ~CodecChangeFlag;
            if (!parseProfile(alternateCodec(codec),command[0]*100,command[1])) return ProbeArguments;
            memcpy(rateCommand,command,sizeof command);
            return SwitchCodec;
        }
        if (!parseProfile(codec,command[0]*100,command[1])) return ProbeArguments;
        NSData *config = configuration(caps,codec);
        if (!config) return ProbeFormat;
        uint8_t body[32] = {seid,7,(uint8_t)config.length};
        memcpy(body+3,config.bytes,config.length);
        if (![session request:Suspend bytes:&seid length:1] ||
            ![session request:Reconfigure bytes:body length:3+config.length] ||
            ![session request:Start bytes:&seid length:1]) return ProbeRejected;
        printf("Reconfigured on existing link: %u Hz\n",rate);
        if (write(control,"S",1)!=1) return ProbeLink;
    }
}

static BOOL startedDirect;
static int splitSend(Signaling *session, uint8_t seid, NSData *config, NSData *caps, Codec codec) {
    uint8_t body[32] = {seid,4,1,0,7,(uint8_t)config.length};
    memcpy(body+6,config.bytes,config.length);
    if (![session request:Configure bytes:body length:6+config.length]) return session.requestError;
    int result = ProbeMedia;
    uint8_t openCommand[] = {'O', ((const uint8_t *)config.bytes)[9]};
    if (![session request:Open bytes:&seid length:1]) result = session.requestError;
    else if (!cancelled() && write(control,openCommand,2)==2 && nextCode(control,7)=='R') {
        if (![session request:Start bytes:&seid length:1]) result = session.requestError;
        else if (write(control,"S",1)==1) {
            startedDirect = YES;
            puts("Start accepted");
            result = awaitMedia(session,seid,caps,codec);
        }
    }
    BOOL close = result == ProbeSuccess || result == SwitchCodec;
    if (!disconnected && ![session request:close ? Close : Abort bytes:&seid length:1] &&
        result == SwitchCodec) return ProbeRejected;
    return result;
}

static int startEndpoint(Signaling *session, Codec codec, double start, BOOL initial) {
    NSData *endpoints = [session request:Discover bytes:NULL length:0];
    if (!endpoints && session.requestError == ProbeTimeout && !cancelled())
        endpoints = [session request:Discover bytes:NULL length:0];
    if (session.signalSocket && !endpoints && !cancelled()) return ProbeSignaling;
    printf("Discover: %zu endpoint(s)\n",endpoints.length/2);
    const uint8_t *p = endpoints.bytes;
    int result = endpoints.length ? ProbeFormat : session.requestError ?: ProbeLink;
    uint8_t selected = 0, alternateRates = 0;
    NSData *selectedCaps = nil, *config = nil;
    for (unsigned i=0; i+1<endpoints.length && now()-start < 12 && !cancelled(); i+=2) {
        uint8_t seid = p[i] & 0xfc;
        if (!seid || seid == 0xfc || (p[i+1] & 0xf8) != 8) continue;
        NSData *caps = [session request:Capabilities bytes:&seid length:1];
        if (!caps) { result = session.requestError; break; }
        if (streaming && !(p[i] & 2)) {
            NSData *other = matchingConfiguration(caps,alternateCodec(codec),0xff,NO);
            if (other) alternateRates |= ((const uint8_t *)other.bytes)[8];
        }
        if (selected) continue;
        NSData *match = configuration(caps, codec);
        if (!match) continue;
        if (p[i] & 2) { result = ProbeBusy; continue; }
        selected = seid;
        selectedCaps = caps;
        config = match;
        if (!streaming) break;
    }
    if (selected) {
        // Check the other codec before there is audio to interrupt.
        if (streaming && !reportStatus('C',alternateRates)) return ProbeLink;
        printf("Endpoint %u, alternate rate mask 0x%02x\n",selected>>2,alternateRates);
        while (initial && !disconnected && !cancelled() && now()-start < 2.25) waitFor(0.025);
        result = disconnected || cancelled() ? ProbeLink : splitSend(session,selected,config,selectedCaps,codec);
    }
    return result;
}

static int attempt(IOBluetoothDevice *device, Codec codec, MediaSession *signal, BOOL useSocket) {
    Signaling *session = [Signaling new];
    session.openTimeout = 2;
    IOBluetoothL2CAPChannel *channel = nil;
    double start = now();
    if (signal) {
        if (![signal open]) return ProbeSignaling;
        session.signalSocket = signal;
        printf("Signal opened in place %.3fs\n",now()-start);
    } else {
        IOReturn status = [session openChannel:&channel device:device];
        if (status || !channel) return ProbeSignaling;
        session.channel = channel;
    }
    int result = startEndpoint(session,codec,start,YES);
    while (result == SwitchCodec && !disconnected && !cancelled()) {
        // CLOSE has been accepted. Retire the previous media socket before
        // opening the new endpoint; no HAL handoff or ACL close here.
        endMedia();
        codec = alternateCodec(codec);
        if (!device.isConnected || !prepare(device,codec,rateCommand[1],useSocket)) {
            result = ProbeLink;
            break;
        }
        result = startEndpoint(session,codec,now(),NO);
        if (result != ProbeSuccess && result != SwitchCodec) {
            fprintf(stderr,"Endpoint switch failed: %d\n",result);
            result = ProbeRejected;
        }
    }
    if (result == SwitchCodec) result = ProbeLink;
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

// Release macOS profiles, then open signaling in the short interval
// between the stereo endpoint disappearing and the underlying link closing.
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
        if (!device.isConnected) [device openConnection];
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
    BOOL useSocket = YES;
    for (unsigned round=0; round<3 && !cancelled(); ++round) {
        // Only the first attempt reuses a connected headset. Check the
        // Classic service before disturbing the route. Public IOBluetooth
        // clients need to witness a fresh connection on fallback.
        MediaSession *signal = !round && !restoreOnly && speaker ? [MediaSession new] : nil;
        BOOL inPlace = signal && device.isConnected && [signal lookup:device];
        if (cancelled()) break;
        if (runningMic(name)) { result = 16; break; }
        if (!inPlace && !releaseLink(device,name)) break;
        disconnected = NO;
        BOOL warm = inPlace && prepare(device,codec,quality,useSocket);
        BOOL handoff = warm && handoffLink(device,name);
        // Snapshot the fallback while the original stereo endpoint is gone,
        // before a fresh connection can publish a replacement with a new ID.
        if (!fallbackOutput && (!inPlace || handoff)) {
            fallbackOutput = current(kAudioHardwarePropertyDefaultOutputDevice);
            fallbackEffects = current(kAudioHardwarePropertyDefaultSystemOutputDevice);
            fallbackInput = current(kAudioHardwarePropertyDefaultInputDevice);
        }
        if (restoreOnly || cancelled()) { endMedia(); result = ProbeSuccess; break; }
        if (!inPlace) {
            warm = prepare(device,codec,quality,useSocket);
            if (warm) [device openConnection];
            // Keep a final attempt for headsets that drop the ACL on handoff.
            handoff = warm && round < 2 && device.isConnected && handoffLink(device,name);
        }
        if (inPlace && !handoff) warm = NO;
        if (runningMic(name)) result = 16;
        else if (warm && device.isConnected && !cancelled()) {
            printf("HAL handoff=%d\n",handoff);
            result = attempt(device,codec,inPlace ? signal : nil,useSocket);
        } else result = ProbeSignaling;
        [signal invalidate];
        endMedia();
        if (result == ProbeMedia) useSocket = NO;
        printf("Attempt %u: %d\n",round+1,result);
        if (result != ProbeSignaling && result != ProbeMedia && result != ProbeTimeout && result != ProbeBusy) break;
        if (round < 2) waitFor(0.25 + 0.2*round);
    }
    // A headset that went away during playback must stay disconnected.
    // Opening it here would mask the next real connection from the menu.
    if (streaming && startedDirect && !device.isConnected && result != ProbeSuccess)
        return ProbeLink;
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
        if (argc==7 && !strcmp(argv[1],"--media-wait")) {
            NSString *uid = NSProcessInfo.processInfo.environment[@"MIXBLOOM_OUTPUT_UID"];
            if (!addressPrefix(uid)) return ProbeArguments;
            Codec codec = !strcmp(argv[2],"v5") ? LHDC : LDAC;
            streaming = !strcmp(argv[5],"live");
            if (!parseProfile(codec,atoi(argv[3]),atoi(argv[4]))) return ProbeArguments;
            IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:uid];
            if (!device || !device.isPaired) return ProbeMissing;
            ConnectionListener *listener __attribute__((objc_precise_lifetime)) = [ConnectionListener new];
            IOReturn start = device.isConnected ? noErr : [device openConnection:listener];
            if ((start && !device.isConnected) || write(STDOUT_FILENO,"I",1)!=1 || nextCode(STDOUT_FILENO,25)!='O') return ProbeLink;
            int limits = nextCode(STDOUT_FILENO,1);
            if (limits < 0) return ProbeLink;
            v5Limits = (uint8_t)limits;
            framed = streaming;
            return runMedia(device,codec,!strcmp(argv[6],"classic"));
        }
        if (argc==6 && !strcmp(argv[5],"--direct")) {
            Codec codec = !strcmp(argv[2],"v5") ? LHDC : LDAC;
            unsigned quality = atoi(argv[4]);
            if ((strcmp(argv[2],"v5") && strcmp(argv[2],"ldac")) ||
                !parseProfile(codec,atoi(argv[3]),quality)) return ProbeArguments;
            streaming = YES;
            if (!strcmp(argv[1],"--offline") && !NSProcessInfo.processInfo.environment[@"MIXBLOOM_OUTPUT_UID"]) {
                framed = YES;
                return encodeStream(codec,nil);
            }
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
