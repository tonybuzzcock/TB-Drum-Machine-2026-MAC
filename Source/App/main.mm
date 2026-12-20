// main.mm
// TB Drum Machine: the stand-alone app. Window and menus, CoreAudio output,
// CoreMIDI input (clock, start/stop, notes), session autosave, and an offscreen
// self-test used by the GitHub build (--selftest <dir>).
// macOS 11 and later, universal (2026 MAC build); manual retain/release.

#import <Cocoa/Cocoa.h>
#include <AudioUnit/AudioUnit.h>
#include <AudioToolbox/AudioToolbox.h>
#include <CoreMIDI/CoreMIDI.h>
#include <mach/mach_time.h>

#include "AppCore.h"
#include "../Engine/Wav.h"
#import "MainView.h"
#include "PluginHost.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <stdint.h>
#include <string>
#include <vector>
#if defined (__SSE__) || defined (__x86_64__)
#include <xmmintrin.h>
#endif

using namespace tbdm;

static AppCore* gCore = 0;

//==============================================================================
// Audio

static OSStatus renderCallback (void* ref, AudioUnitRenderActionFlags* flags, const AudioTimeStamp* ts,
                                UInt32 bus, UInt32 frames, AudioBufferList* io)
{
    (void) flags; (void) ts; (void) bus;
    AppCore* c = (AppCore*) ref;
#if defined (__SSE__) || defined (__x86_64__)
    const unsigned int csr = _mm_getcsr();
    _mm_setcsr (csr | 0x8040);    // flush denormals to zero
#endif
#if defined (__aarch64__)
    uint64_t oldFpcr;
    __asm__ __volatile__ ("mrs %0, fpcr" : "=r" (oldFpcr));
    __asm__ __volatile__ ("msr fpcr, %0" : : "r" (oldFpcr | (1ull << 24)));   // flush denormals (FZ) on Apple Silicon
#endif
    if (io->mNumberBuffers >= 2)
        c->engine.render ((float*) io->mBuffers[0].mData, (float*) io->mBuffers[1].mData, (int) frames);
    else if (io->mNumberBuffers == 1)
    {
        static float scratch[4096];
        float* L = (float*) io->mBuffers[0].mData;
        UInt32 done = 0;
        while (done < frames)
        {
            const int n = (int) ((frames - done) > 4096 ? 4096 : (frames - done));
            c->engine.render (L + done, scratch, n);
            done += (UInt32) n;
        }
    }
#if defined (__aarch64__)
    __asm__ __volatile__ ("msr fpcr, %0" : : "r" (oldFpcr));
#endif
#if defined (__SSE__) || defined (__x86_64__)
    _mm_setcsr (csr);
#endif
    return noErr;
}

static AudioUnit gOutput = 0;

static bool startAudio (AppCore* c)
{
    AudioComponentDescription d;
    std::memset (&d, 0, sizeof (d));
    d.componentType = kAudioUnitType_Output;
    d.componentSubType = kAudioUnitSubType_DefaultOutput;
    d.componentManufacturer = kAudioUnitManufacturer_Apple;
    AudioComponent comp = AudioComponentFindNext (0, &d);
    if (! comp) return false;
    if (AudioComponentInstanceNew (comp, &gOutput) != noErr) { gOutput = 0; return false; }

    AudioStreamBasicDescription dev;
    UInt32 size = sizeof (dev);
    double rate = 44100.0;
    if (AudioUnitGetProperty (gOutput, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &dev, &size) == noErr
        && dev.mSampleRate > 8000.0)
        rate = dev.mSampleRate;

    AudioStreamBasicDescription f;
    std::memset (&f, 0, sizeof (f));
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    f.mChannelsPerFrame = 2;
    f.mBitsPerChannel = 32;
    f.mBytesPerFrame = 4;
    f.mFramesPerPacket = 1;
    f.mBytesPerPacket = 4;
    AudioUnitSetProperty (gOutput, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof (f));

    AURenderCallbackStruct cb;
    cb.inputProc = renderCallback;
    cb.inputProcRefCon = c;
    AudioUnitSetProperty (gOutput, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof (cb));

    c->engine.lock();
    c->engine.setSampleRate (rate);
    c->engine.unlock();
    if (AudioUnitInitialize (gOutput) != noErr || AudioOutputUnitStart (gOutput) != noErr)
    {
        AudioComponentInstanceDispose (gOutput);
        gOutput = 0;
        return false;
    }
    return true;
}

static void stopAudio()
{
    if (! gOutput) return;
    AudioOutputUnitStop (gOutput);
    AudioUnitUninitialize (gOutput);
    AudioComponentInstanceDispose (gOutput);
    gOutput = 0;
}

//==============================================================================
// MIDI in: clock, start/continue/stop, notes (any channel) play the pads

static MIDIClientRef gMidiClient = 0;
static MIDIPortRef gMidiIn = 0;
static std::vector<MIDIEndpointRef> gConnected;
static double gTicksToSec = 1e-9;
static UInt64 gLastClock = 0;

static void midiRead (const MIDIPacketList* list, void* ref, void* src)
{
    (void) src;
    AppCore* c = (AppCore*) ref;
    const MIDIPacket* pk = &list->packet[0];
    for (UInt32 i = 0; i < list->numPackets; ++i)
    {
        const UInt64 now = pk->timeStamp ? pk->timeStamp : mach_absolute_time();
        unsigned char status = 0;
        int need = 0, have = 0;
        unsigned char dat[2] = { 0, 0 };
        for (UInt16 b = 0; b < pk->length; ++b)
        {
            const unsigned char x = pk->data[b];
            if (x >= 0xF8)
            {
                c->engine.lock();
                if (x == 0xF8)
                {
                    const double dt = gLastClock ? (double) (now - gLastClock) * gTicksToSec : 0.0;
                    gLastClock = now;
                    c->engine.midiClock (dt);
                }
                else if (x == 0xFA) c->engine.midiStart();
                else if (x == 0xFB) c->engine.midiContinue();
                else if (x == 0xFC) c->engine.midiStop();
                c->engine.unlock();
                continue;
            }
            if (x & 0x80)
            {
                status = x;
                have = 0;
                const unsigned char hi = x & 0xF0;
                need = (hi == 0xC0 || hi == 0xD0) ? 1 : (x >= 0xF0 ? 0 : 2);
                if (x == 0xF0 || x == 0xF7) need = 0;
                continue;
            }
            if (need == 0) continue;
            dat[have++] = x;
            if (have < need) continue;
            have = 0;
            if ((status & 0xF0) == 0x90 && dat[1] > 0)
            {
                c->engine.lock();
                c->engine.midiNote (dat[0], dat[1]);
                c->engine.unlock();
                if (c->engine.isRecording()) c->dirty = true;
            }
        }
        pk = MIDIPacketNext (pk);
    }
}

static void connectMidiSources()
{
    if (! gMidiIn) return;
    const ItemCount n = MIDIGetNumberOfSources();
    for (ItemCount i = 0; i < n; ++i)
    {
        MIDIEndpointRef s = MIDIGetSource (i);
        bool already = false;
        for (size_t k = 0; k < gConnected.size(); ++k) already = already || gConnected[k] == s;
        if (! already && MIDIPortConnectSource (gMidiIn, s, 0) == noErr) gConnected.push_back (s);
    }
}

static void midiNotify (const MIDINotification* n, void* ref)
{
    (void) ref;
    if (n && n->messageID == kMIDIMsgSetupChanged)
        dispatch_async (dispatch_get_main_queue(), ^{ connectMidiSources(); });
}

static void startMidi (AppCore* c)
{
    mach_timebase_info_data_t tb;
    mach_timebase_info (&tb);
    gTicksToSec = (double) tb.numer / (double) tb.denom * 1e-9;
    if (MIDIClientCreate (CFSTR ("TB Drum Machine"), midiNotify, c, &gMidiClient) != noErr) return;
    if (MIDIInputPortCreate (gMidiClient, CFSTR ("TB Drum Machine In"), midiRead, c, &gMidiIn) != noErr) return;
    connectMidiSources();
}

//==============================================================================
// Kits, demo patterns, paths

static float* testTone (int frames, double freq, double fs, double decay)
{
    float* d = new float[frames];
    for (int i = 0; i < frames; ++i)
        d[i] = (float) (0.5 * std::sin (2.0 * M_PI * freq * i / fs) * std::exp (-i / (decay * fs)));
    return d;
}

static void setStep (tbdm::Pattern& P, int t, int k, int choice = 0, int flam = 0, int sub = 1)
{
    tbdm::Step& s = P.tracks[t].steps[k];
    s.on = 1;
    s.choice = (unsigned char) choice;
    s.flam = (unsigned char) flam;
    s.sub = (unsigned char) sub;
}

// First run: a groove in each kit (patterns 1-3)
static void makeDemo (tbdm::Song& s)
{
    s.setDefaults();
    const char* names[3] = { "707 GROOVE", "CR-78 GROOVE", "LM-1 GROOVE" };
    for (int k = 0; k < 3; ++k)
    {
        tbdm::Pattern& P = s.patterns[k];
        P.kit = k;
        std::strcpy (P.name, names[k]);
        setStep (P, 0, 0); setStep (P, 0, 6); setStep (P, 0, 10);
        setStep (P, 1, 4); setStep (P, 1, 12, k == 1 ? 0 : 1);
        for (int q = 0; q < 16; q += 2) setStep (P, 7, q, q == 14 ? 1 : 0);
        setStep (P, 7, 15, 0, 0, 2);
        setStep (P, kAccentTrack, 0);
        setStep (P, kAccentTrack, 12);
        if (k == 0) { setStep (P, 6, 12, 0); setStep (P, 2, 13, 0, 1); setStep (P, 3, 14); setStep (P, 4, 15); setStep (P, 8, 0); setStep (P, 5, 11, 1); }
        if (k == 1) { setStep (P, 2, 3); setStep (P, 2, 11); setStep (P, 4, 7); setStep (P, 4, 14); P.tracks[6].length = 3; setStep (P, 6, 1); }
        if (k == 2) { setStep (P, 2, 13); setStep (P, 3, 14); setStep (P, 4, 15); setStep (P, 9, 0); setStep (P, 9, 8); }
    }
    s.tempo = 112.0f;
}

static std::string supportDirectory()
{
    const char* env = std::getenv ("TBDM_SUPPORT_DIR");
    if (env && *env) return env;
    return std::string ([NSHomeDirectory() UTF8String]) + "/Library/Application Support/TB/TB Drum Machine";
}

static void makeDirs (const std::string& path)
{
    [[NSFileManager defaultManager] createDirectoryAtPath: [NSString stringWithUTF8String: path.c_str()]
                              withIntermediateDirectories: YES attributes: nil error: nil];
}

static void loadKits (AppCore* c)
{
    std::vector<std::string> places;
    const char* env = std::getenv ("TBDM_KITS_DIR");
    if (env && *env) places.push_back (env);
    places.push_back (c->supportDir + "/Kits");
    NSString* res = [[NSBundle mainBundle] resourcePath];
    if (res) places.push_back (std::string ([res UTF8String]) + "/Kits");
    NSString* beside = [[[NSBundle mainBundle] bundlePath] stringByDeletingLastPathComponent];
    if (beside) places.push_back (std::string ([beside UTF8String]) + "/Kits");

    if (gOutput) AudioOutputUnitStop (gOutput);
    c->engine.lock();
    c->samplesLoaded = 0;
    c->kitsDir = c->supportDir + "/Kits";
    for (size_t i = 0; i < places.size(); ++i)
    {
        const int n = c->kits.load (places[i].c_str());
        if (n > 0) { c->samplesLoaded = n; c->kitsDir = places[i]; break; }
    }
    c->engine.unlock();
    if (gOutput) AudioOutputUnitStart (gOutput);
}

//==============================================================================
// App delegate

@interface TBDrumMachineApp : NSObject <NSApplicationDelegate, NSWindowDelegate>
{
    NSWindow* window;
    TBDrumMachineView* view;
    NSTimer* autosave;
    std::string testDir;
    int failures;
}
- (void) setTestDir: (const char*) d;
@end

@implementation TBDrumMachineApp

- (void) setTestDir: (const char*) d { testDir = d ? d : ""; }

- (void) addItem: (NSMenu*) m title: (NSString*) t action: (SEL) a key: (NSString*) k mods: (NSUInteger) mods
{
    NSMenuItem* it = [[[NSMenuItem alloc] initWithTitle: t action: a keyEquivalent: k] autorelease];
    [it setKeyEquivalentModifierMask: mods];
    [it setTarget: (a == @selector (terminate:) || a == @selector (hide:) || a == @selector (orderFrontStandardAboutPanel:)
                    || a == @selector (performMiniaturize:)) ? nil : self];
    [m addItem: it];
}

- (void) buildMenus
{
    NSMenu* bar = [[[NSMenu alloc] init] autorelease];
    NSMenuItem* appItem = [[[NSMenuItem alloc] init] autorelease];
    NSMenu* app = [[[NSMenu alloc] initWithTitle: @"TB Drum Machine"] autorelease];
    [self addItem: app title: @"About TB Drum Machine" action: @selector (orderFrontStandardAboutPanel:) key: @"" mods: 0];
    [app addItem: [NSMenuItem separatorItem]];
    [self addItem: app title: @"Hide TB Drum Machine" action: @selector (hide:) key: @"h" mods: NSCommandKeyMask];
    [self addItem: app title: @"Quit TB Drum Machine" action: @selector (terminate:) key: @"q" mods: NSCommandKeyMask];
    [appItem setSubmenu: app];
    [bar addItem: appItem];

    NSMenuItem* fileItem = [[[NSMenuItem alloc] init] autorelease];
    NSMenu* file = [[[NSMenu alloc] initWithTitle: @"File"] autorelease];
    [self addItem: file title: @"New Session" action: @selector (newSession:) key: @"n" mods: NSCommandKeyMask];
    [self addItem: file title: @"Open Session…" action: @selector (openSession:) key: @"o" mods: NSCommandKeyMask];
    [self addItem: file title: @"Save Session As…" action: @selector (saveSessionAs:) key: @"s" mods: NSCommandKeyMask];
    [file addItem: [NSMenuItem separatorItem]];
    [self addItem: file title: @"Export Audio…" action: @selector (exportWav:) key: @"e" mods: NSCommandKeyMask];
    [self addItem: file title: @"Export MIDI…" action: @selector (exportMidi:) key: @"e" mods: NSCommandKeyMask | NSShiftKeyMask];
    [fileItem setSubmenu: file];
    [bar addItem: fileItem];

    NSMenuItem* kitItem = [[[NSMenuItem alloc] init] autorelease];
    NSMenu* kits = [[[NSMenu alloc] initWithTitle: @"Kits"] autorelease];
    [self addItem: kits title: @"Show Kits Folder" action: @selector (showKitsFolder:) key: @"" mods: 0];
    [self addItem: kits title: @"Reload Kits" action: @selector (reloadKits:) key: @"r" mods: NSCommandKeyMask | NSShiftKeyMask];
    [kitItem setSubmenu: kits];

    NSMenuItem* plugItem = [[[NSMenuItem alloc] init] autorelease];
    NSMenu* plugs = [[[NSMenu alloc] initWithTitle: @"Plug-ins"] autorelease];
    [self addItem: plugs title: @"Rescan TB Plug-ins" action: @selector (rescanPlugins:) key: @"" mods: 0];
    [plugItem setSubmenu: plugs];
    [bar addItem: plugItem];
    [bar addItem: kitItem];

    NSMenuItem* viewItem = [[[NSMenuItem alloc] init] autorelease];
    NSMenu* pages = [[[NSMenu alloc] initWithTitle: @"View"] autorelease];
    [self addItem: pages title: @"Pads" action: @selector (showPads:) key: @"1" mods: NSCommandKeyMask];
    [self addItem: pages title: @"Steps" action: @selector (showSteps:) key: @"2" mods: NSCommandKeyMask];
    [self addItem: pages title: @"Mixer" action: @selector (showMixer:) key: @"3" mods: NSCommandKeyMask];
    [self addItem: pages title: @"Song" action: @selector (showSong:) key: @"4" mods: NSCommandKeyMask];
    [viewItem setSubmenu: pages];
    [bar addItem: viewItem];

    NSMenuItem* winItem = [[[NSMenuItem alloc] init] autorelease];
    NSMenu* win = [[[NSMenu alloc] initWithTitle: @"Window"] autorelease];
    [self addItem: win title: @"Minimize" action: @selector (performMiniaturize:) key: @"m" mods: NSCommandKeyMask];
    [winItem setSubmenu: win];
    [bar addItem: winItem];
    [NSApp setMainMenu: bar];
    [NSApp setWindowsMenu: win];
}

- (void) showPads: (id) s { (void) s; [view setPage: kPagePads]; }
- (void) showSteps: (id) s { (void) s; [view setPage: kPageSteps]; }
- (void) showMixer: (id) s { (void) s; [view setPage: kPageMixer]; }
- (void) showSong: (id) s { (void) s; [view setPage: kPageSong]; }
- (void) exportWav: (id) s { [view exportWav: s]; }
- (void) exportMidi: (id) s { [view exportMidi: s]; }

- (SessionState) stateNow
{
    tbdm::SessionState st;
    st.currentPattern = gCore->engine.currentPattern();
    st.songMode = gCore->engine.songMode();
    st.externalSync = gCore->engine.externalSync();
    st.page = [view page];
    return st;
}

- (void) applyState: (const tbdm::SessionState&) st
{
    tbdm::Engine& e = gCore->engine;
    e.stop();
    e.setExternalSync (st.externalSync);
    e.setSongMode (false);
    e.selectPattern (st.currentPattern);
    e.setSongMode (st.songMode);
    if (st.songMode && e.song().numEntries == 0) e.setSongMode (false);
}

- (void) saveNow
{
    appSyncInsertStates (gCore);       // the plugins' settings go in the session
    tbdm::Song copy;
    gCore->engine.lock();
    copy = gCore->engine.song();
    gCore->engine.unlock();
    makeDirs (gCore->supportDir);
    if (saveSession (gCore->sessionPath.c_str(), copy, [self stateNow])) gCore->dirty = false;
}

- (void) autosaveTick: (NSTimer*) t
{
    (void) t;
    if (gCore->dirty) [self saveNow];
}

- (void) newSession: (id) s
{
    (void) s;
    NSAlert* a = [[[NSAlert alloc] init] autorelease];
    [a setMessageText: @"Start a new session?"];
    [a setInformativeText: @"All 16 patterns, the song and the mixer go back to the start. Use Save Session As first to keep this one."];
    [a addButtonWithTitle: @"New Session"];
    [a addButtonWithTitle: @"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    [view closeAllEditors];
    appRemoveAllInserts (gCore);
    gCore->engine.lock();
    makeDemo (gCore->engine.song());
    tbdm::SessionState st;
    [self applyState: st];
    gCore->engine.unlock();
    gCore->dirty = true;
    [view refreshAll];
    [view showMessage: "NEW SESSION"];
}

- (void) openSession: (id) s
{
    (void) s;
    NSOpenPanel* op = [NSOpenPanel openPanel];
    [op setAllowedFileTypes: [NSArray arrayWithObjects: @"tbdm", @"txt", nil]];
    if ([op runModal] != NSFileHandlingPanelOKButton) return;
    tbdm::Song song;
    tbdm::SessionState st;
    if (! loadSession ([[[op URL] path] UTF8String], song, st))
    {
        [view showMessage: "THAT ISN'T A TB DRUM MACHINE SESSION"];
        return;
    }
    [view closeAllEditors];
    appRemoveAllInserts (gCore);
    gCore->engine.lock();
    gCore->engine.song() = song;
    [self applyState: st];
    gCore->engine.unlock();
    appRestoreInserts (gCore);
    [view setPage: st.page];
    gCore->dirty = true;
    [view refreshAll];
    [view showMessage: "SESSION OPENED"];
}

- (void) saveSessionAs: (id) s
{
    (void) s;
    NSSavePanel* sp = [NSSavePanel savePanel];
    [sp setAllowedFileTypes: [NSArray arrayWithObject: @"tbdm"]];
    [sp setNameFieldStringValue: @"My Drum Session.tbdm"];
    if ([sp runModal] != NSFileHandlingPanelOKButton) return;
    tbdm::Song copy;
    gCore->engine.lock();
    copy = gCore->engine.song();
    gCore->engine.unlock();
    const bool ok = saveSession ([[[sp URL] path] UTF8String], copy, [self stateNow]);
    [view showMessage: ok ? "SESSION SAVED" : "COULDN'T SAVE THE SESSION"];
}

- (void) showKitsFolder: (id) s
{
    (void) s;
    std::string dir = gCore->samplesLoaded > 0 ? gCore->kitsDir : gCore->supportDir + "/Kits";
    makeDirs (dir);
    NSURL* u = [NSURL fileURLWithPath: [NSString stringWithUTF8String: dir.c_str()]];
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs: [NSArray arrayWithObject: u]];
    if (gCore->samplesLoaded == 0)
        [view showMessage: "PUT THE KIT FOLDERS IN HERE, THEN KITS > RELOAD KITS"];
}

- (void) reportKits
{
    char t[160];
    if (gCore->samplesLoaded == 0) std::snprintf (t, sizeof (t), "NO KITS FOUND: KITS MENU > SHOW KITS FOLDER");
    else
    {
        int n = std::snprintf (t, sizeof (t), "KITS ");
        for (int k = 0; k < kNumKits && n < (int) sizeof (t); ++k)
            n += std::snprintf (t + n, sizeof (t) - n, "  %s %d/%d", kitDef (k).name, gCore->kits.samplesLoaded (k), gCore->kits.samplesExpected (k));
    }
    [view showMessage: t];
}

- (void) rescanPlugins: (id) s
{
    (void) s;
    const int n = gCore->plugins->scan();
    char t[96];
    std::snprintf (t, sizeof (t), "FOUND %d TB PLUG-IN%s FOR THE INSERTS", n, n == 1 ? "" : "S");
    [view showMessage: t];
}

- (void) reloadKits: (id) s
{
    (void) s;
    loadKits (gCore);
    [view refreshAll];
    [self reportKits];
}

- (void) applicationDidFinishLaunching: (NSNotification*) n
{
    (void) n;
    failures = 0;
    gCore->supportDir = supportDirectory();
    gCore->sessionPath = gCore->supportDir + "/Session.txt";
    if (! gCore->testMode) [self buildMenus];
    // the user's TB plugins, for the inserts
    gCore->plugins = new PluginRegistry();
    gCore->plugins->scan();
    appSetHostDirtyFlag (&gCore->dirty);

    // the session from last time, or the demo grooves on first run
    tbdm::Song song;
    tbdm::SessionState st;
    if (! loadSession (gCore->sessionPath.c_str(), song, st))
    {
        makeDemo (song);
        st = SessionState();
    }
    gCore->engine.song() = song;
    [self applyState: st];

    if (gCore->testMode)
    {
        for (int k = 0; k < kNumKits; ++k)
            for (int p = 0; p < kNumPads; ++p)
                for (int c = 0; c < 2; ++c)
                    for (int f = 0; f < kNumFlams; ++f)
                        if (kitDef (k).pads[p].file[c][f])
                            gCore->kits.setSample (k, p, c, f, testTone (6000, 120.0 + 40.0 * p, 44100.0, 0.04), 6000, 44100.0);
        gCore->samplesLoaded = 40;
    }
    else loadKits (gCore);

    window = [[NSWindow alloc] initWithContentRect: NSMakeRect (0, 0, kViewWidth, kViewHeight)
                                         styleMask: NSTitledWindowMask | NSClosableWindowMask | NSMiniaturizableWindowMask | NSResizableWindowMask
                                           backing: NSBackingStoreBuffered defer: NO];
    [window setTitle: @"TB Drum Machine"];
    [window setReleasedWhenClosed: NO];
    [window setDelegate: self];
    view = [[TBDrumMachineView alloc] initWithFrame: NSMakeRect (0, 0, kViewWidth, kViewHeight) core: gCore];
    [window setContentView: view];
    [view setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];
    // resize from the corner, keeping the panel's proportions
    [window setContentAspectRatio: NSMakeSize (kViewWidth, kViewHeight)];
    [window setContentMinSize: NSMakeSize (kViewWidth * 0.5, kViewHeight * 0.5)];
    [window setContentMaxSize: NSMakeSize (kViewWidth * 2.0, kViewHeight * 2.0)];
    [view setPage: st.page];

    if (gCore->testMode)
    {
        [self runSelfTest];
        return;
    }
    // first launch: as big as fits the screen, up to full size; after that the
    // size and place it was left at
    {
        const NSRect vis = [[NSScreen mainScreen] visibleFrame];
        CGFloat sc = 1.0;
        const NSRect fr = [window frameRectForContentRect: NSMakeRect (0, 0, kViewWidth, kViewHeight)];
        const CGFloat chromeH = fr.size.height - kViewHeight;
        if (kViewWidth > vis.size.width - 20.0) sc = (vis.size.width - 20.0) / kViewWidth;
        if (kViewHeight * sc > vis.size.height - chromeH - 20.0) sc = (vis.size.height - chromeH - 20.0) / kViewHeight;
        if (sc < 0.5) sc = 0.5;
        [window setContentSize: NSMakeSize (std::floor (kViewWidth * sc), std::floor (kViewHeight * sc))];
    }
    [window center];
    [window setFrameAutosaveName: @"TBDrumMachineWindow"];
    [window makeKeyAndOrderFront: nil];
    [window makeFirstResponder: view];
    [NSApp activateIgnoringOtherApps: YES];

    gCore->audioRunning = startAudio (gCore);
    appRestoreInserts (gCore);         // at the audio device's sample rate
    startMidi (gCore);
    if (! gCore->audioRunning) [view showMessage: "NO AUDIO OUTPUT FOUND"];
    else [self reportKits];

    autosave = [[NSTimer scheduledTimerWithTimeInterval: 5.0 target: self selector: @selector (autosaveTick:) userInfo: nil repeats: YES] retain];
}

- (BOOL) applicationShouldTerminateAfterLastWindowClosed: (NSApplication*) a { (void) a; return YES; }

- (void) applicationWillTerminate: (NSNotification*) n
{
    (void) n;
    if (gCore->testMode) return;
    if (autosave) { [autosave invalidate]; [autosave release]; autosave = nil; }
    stopAudio();
    [self saveNow];
    [view closeAllEditors];
    appRemoveAllInserts (gCore);
    [view shutdown];
}

//------------------------------------------------------------------------------
// Self-test (GitHub build): drives the panel offscreen and writes screenshots

- (void) check: (bool) ok what: (const char*) what
{
    std::printf ("  %s  %s\n", ok ? "ok  " : "FAIL", what);
    if (! ok) ++failures;
}

- (void) shot: (const char*) name
{
    [view display];
    const NSRect b = [view bounds];
    NSBitmapImageRep* rep = [view bitmapImageRepForCachingDisplayInRect: b];
    [view cacheDisplayInRect: b toBitmapImageRep: rep];
    NSData* png = [rep representationUsingType: NSPNGFileType properties: [NSDictionary dictionary]];
    const std::string path = testDir + "/" + name + ".png";
    [png writeToFile: [NSString stringWithUTF8String: path.c_str()] atomically: YES];
    std::printf ("  wrote %s (%lu bytes)\n", path.c_str(), (unsigned long) [png length]);
}

- (void) click: (NSRect) r { [self clickAt: NSMakePoint (NSMidX (r), NSMidY (r)) flags: 0]; }

- (void) clickAt: (NSPoint) p flags: (NSUInteger) flags
{
    const NSPoint wp = [view convertPoint: p toView: nil];
    NSEvent* d = [NSEvent mouseEventWithType: NSLeftMouseDown location: wp modifierFlags: flags timestamp: 0
                                windowNumber: [window windowNumber] context: nil eventNumber: 0 clickCount: 1 pressure: 1.0f];
    NSEvent* u = [NSEvent mouseEventWithType: NSLeftMouseUp location: wp modifierFlags: flags timestamp: 0
                                windowNumber: [window windowNumber] context: nil eventNumber: 0 clickCount: 1 pressure: 1.0f];
    [view mouseDown: d];
    [view mouseUp: u];
}

- (void) drag: (NSPoint) from to: (NSPoint) to
{
    NSEvent* d = [NSEvent mouseEventWithType: NSLeftMouseDown location: [view convertPoint: from toView: nil] modifierFlags: 0 timestamp: 0
                                windowNumber: [window windowNumber] context: nil eventNumber: 0 clickCount: 1 pressure: 1.0f];
    [view mouseDown: d];
    for (int i = 1; i <= 8; ++i)
    {
        const NSPoint p = NSMakePoint (from.x + (to.x - from.x) * i / 8.0, from.y + (to.y - from.y) * i / 8.0);
        NSEvent* m = [NSEvent mouseEventWithType: NSLeftMouseDragged location: [view convertPoint: p toView: nil] modifierFlags: 0 timestamp: 0
                                    windowNumber: [window windowNumber] context: nil eventNumber: 0 clickCount: 1 pressure: 1.0f];
        [view mouseDragged: m];
    }
    NSEvent* u = [NSEvent mouseEventWithType: NSLeftMouseUp location: [view convertPoint: to toView: nil] modifierFlags: 0 timestamp: 0
                                windowNumber: [window windowNumber] context: nil eventNumber: 0 clickCount: 1 pressure: 1.0f];
    [view mouseUp: u];
}

- (void) pump: (double) secs
{
    [[NSRunLoop currentRunLoop] runUntilDate: [NSDate dateWithTimeIntervalSinceNow: secs]];
}

- (void) renderFor: (double) secs
{
    std::vector<float> L (512), R (512);
    long n = (long) (secs * gCore->engine.sampleRate());
    while (n > 0) { gCore->engine.render (&L[0], &R[0], 512); n -= 512; }
}

- (void) runSelfTest
{
    tbdm::Engine& e = gCore->engine;
    e.setSampleRate (44100.0);
    std::printf ("Panel self-test\n");
    [view setPage: kPageSteps];
    [self shot: "steps_707"];

    // steps: kick (row 1) step 3 on, then off by painting
    [self click: [view rectForStep: 2 row: [view rowForPad: 0]]];
    [self check: e.song().patterns[0].tracks[0].steps[2].on == 1 what: "click a step: on"];
    [self drag: NSMakePoint (NSMidX ([view rectForStep: 1 row: [view rowForPad: 8]]), NSMidY ([view rectForStep: 1 row: [view rowForPad: 8]]))
            to: NSMakePoint (NSMidX ([view rectForStep: 5 row: [view rowForPad: 8]]), NSMidY ([view rectForStep: 5 row: [view rowForPad: 8]]))];
    bool painted = true;
    for (int k = 1; k <= 5; ++k) painted = painted && e.song().patterns[0].tracks[8].steps[k].on;
    [self check: painted what: "drag paints steps 2-6 on the crash row"];
    [self click: [view rectForEditMode: 3]];
    [self click: [view rectForStep: 2 row: [view rowForPad: 0]]];
    [self check: e.song().patterns[0].tracks[0].steps[2].sub == 2 what: "HITS mode: step split in 2"];
    [self click: [view rectForEditMode: 2]];
    [self click: [view rectForStep: 4 row: [view rowForPad: 1]]];       // snare step 5 is SD A in the demo: no flams
    [self click: [view rectForStep: 12 row: [view rowForPad: 1]]];      // step 13 is SD B
    [self check: e.song().patterns[0].tracks[1].steps[12].flam == 1 what: "FLAM mode: SD B step gets Flam A"];
    [self check: e.song().patterns[0].tracks[1].steps[4].flam == 0 what: "FLAM mode: SD A has no flams"];
    [self click: [view rectForEditMode: 1]];
    [self click: [view rectForStep: 0 row: [view rowForPad: 0]]];
    [self check: e.song().patterns[0].tracks[0].steps[0].choice == 1 what: "A/B mode: kick step 1 becomes BD B"];
    [self click: [view rectForEditMode: 0]];
    [self shot: "steps_edited"];
    // the A / B switch on a row sets every step in it
    {
        const NSRect sw = [view rectForRowSwitch: [view rowForPad: 0]];
        [self clickAt: NSMakePoint (NSMinX (sw) + sw.size.width * 0.75, NSMidY (sw)) flags: 0];
        bool allB = true;
        for (int k = 0; k < 16; ++k) if (e.song().patterns[0].tracks[0].steps[k].on) allB = allB && e.song().patterns[0].tracks[0].steps[k].choice == 1;
        [self check: allB what: "KICK row switch to B: every kick step plays BD B"];
        [self clickAt: NSMakePoint (NSMinX (sw) + sw.size.width * 0.25, NSMidY (sw)) flags: 0];
        bool allA = true;
        for (int k = 0; k < 16; ++k) if (e.song().patterns[0].tracks[0].steps[k].on) allA = allA && e.song().patterns[0].tracks[0].steps[k].choice == 0;
        [self check: allA what: "...and back to A: every kick step plays BD A"];
    }

    // time signatures
    [view setTimeSignature: tbdm::kSig68];
    bool sigOk = e.song().patterns[0].length == 12;
    for (int t = 0; t < kNumTracks; ++t) sigOk = sigOk && e.song().patterns[0].tracks[t].length == 12;
    [self check: sigOk what: "6/8: pattern and every track 12 steps"];
    [self shot: "steps_6_8"];
    [view setTimeSignature: tbdm::kSig34];
    [self check: e.song().patterns[0].length == 12 && e.song().patterns[0].sig == tbdm::kSig34 what: "3/4: 12 steps"];
    [self shot: "steps_3_4"];
    [view setTimeSignature: tbdm::kSig44];
    [self check: e.song().patterns[0].length == 16 what: "back to 4/4: 16 steps"];

    // play a little to show the playhead
    e.lock(); e.play(); e.unlock();
    [self renderFor: 0.9];
    [self shot: "steps_playing"];
    e.lock(); e.stop(); e.unlock();

    // kits
    [view chooseKit: 1];
    [self check: e.song().patterns[0].kit == kKitCR78 what: "kit button: CR-78"];
    [self shot: "steps_cr78"];
    [self click: [view rectForPatternSlot: 2]];
    [self check: e.currentPattern() == 2 what: "pattern slot 3 selected"];
    [self check: [view rowForPad: 10] == 6 && [view rowForPad: 6] == 10 && [view rowForPad: 5] == 11 what: "LM-1: MID TOM 2 after MID TOM 1, unused pads last"];
    [self shot: "steps_lm1"];
    [self click: [view rectForPatternSlot: 0]];
    [view chooseKit: 0];

    // pads
    [self click: [view rectForTab: kPagePads]];
    [self check: [view page] == kPagePads what: "PADS tab"];
    [self shot: "pads_707"];
    Engine::HitLog lg[8];
    e.setHitLog (lg, 8);
    [self click: [view rectForPad: 0 half: 1]];
    [self check: e.hitLogCount() == 1 && lg[0].pad == 0 && lg[0].choice == 1 what: "right half of KICK plays BD B"];
    [self renderFor: 0.01];
    [self shot: "pads_hit"];
    [self click: [view rectForPad: 7 half: 0]];
    [self check: e.hitLogCount() == 2 && lg[1].pad == 7 && lg[1].choice == 0 what: "left half of HI-HAT plays closed"];
    e.setHitLog (0, 0);
    [view chooseKit: 1];
    [self check: NSMinX ([view rectForPad: 4 half: -1]) == kPanelFrame + 42.0 + 3 * 186.0
                 && NSMinX ([view rectForPad: 2 half: -1]) == kPanelFrame + 42.0 + 4 * 186.0
                 && NSMinX ([view rectForPad: 6 half: -1]) == kPanelFrame + 42.0 + 5 * 186.0
           what: "CR-78: BONGO, CONGA, CABASSA together, empty pads last"];
    [self shot: "pads_cr78"];
    [view chooseKit: 0];
    // KIT drop-down arrows step through all five kits
    [self click: [view rectForKit: -1]];
    [self check: e.song().patterns[0].kit == tbdm::kKitTVOD what: "KIT left arrow from 707 wraps to TVOD"];
    [self shot: "pads_tvod"];
    [self click: [view rectForKit: -1]];
    [self check: e.song().patterns[0].kit == tbdm::kKit8Bit what: "...then 8 BIT"];
    [self shot: "pads_8bit"];
    [self click: [view rectForKit: 1]];
    [self click: [view rectForKit: 1]];
    [self check: e.song().patterns[0].kit == tbdm::kKit707 what: "right arrow back round to 707"];

    // mixer
    [self click: [view rectForTab: kPageMixer]];
    const float before = e.song().channels[0].level;
    [self drag: NSMakePoint (kPanelFrame + 24.0 + 48.0, kPanelFrame + 582.0 - 110.0 * before) to: NSMakePoint (kPanelFrame + 24.0 + 48.0, kPanelFrame + 582.0 - 110.0 * before + 40.0)];
    [self check: e.song().channels[0].level < before - 0.2f what: "fader drag lowers the kick level"];
    [self drag: NSMakePoint (kPanelFrame + 24.0 + 103.0 * 2 + 48.0, kPanelFrame + 270.0) to: NSMakePoint (kPanelFrame + 24.0 + 103.0 * 2 + 48.0, kPanelFrame + 270.0 - 50.0)];
    [self check: e.song().channels[7].tune > 2.0f what: "tune knob drag (3rd strip: hi-hat)"];
    [self shot: "mixer"];

    // song
    [self click: [view rectForTab: kPageSong]];
    [self clickAt: NSMakePoint (kPanelFrame + 24.0 + 56.0, kPanelFrame + 170.0 + 26.0) flags: 0];       // + ADD at slot 1
    [self click: [view rectForPatternSlot: 1]];
    [self clickAt: NSMakePoint (kPanelFrame + 24.0 + 118.0 + 56.0, kPanelFrame + 170.0 + 26.0) flags: 0];
    [self clickAt: NSMakePoint (kPanelFrame + 990.0 + 160.0, kPanelFrame + 444.0 + 16.0) flags: 0];       // repeats +
    [self check: e.song().numEntries == 2 && e.song().entries[1].pattern == 1 && e.song().entries[1].repeats == 2 what: "song: two steps, second plays twice"];
    [self clickAt: NSMakePoint (kPanelFrame + 990.0 + 130.0, kPanelFrame + 186.0 + 15.0) flags: 0];       // song mode ON
    [self check: e.songMode() what: "song mode on"];
    e.lock(); e.play(); e.unlock();
    [self renderFor: 0.5];
    [self shot: "song"];
    e.lock(); e.stop(); e.setSongMode (false); e.unlock();
    [self click: [view rectForPatternSlot: 0]];

    // the M-50 Master sidecar
    [self click: [view rectForPatternSlot: 0]];
    const NSPoint hiCap = [view sidePoint: 3];
    [self drag: hiCap to: NSMakePoint (hiCap.x, hiCap.y - 60.0)];
    [self check: e.song().eqGain[2] > 0.7f what: "sidecar: HIGH boost/cut cap drag"];
    const NSPoint loRing = [view sidePoint: 4];
    [self drag: loRing to: NSMakePoint (loRing.x, loRing.y - 50.0)];
    [self check: e.song().eqFreq[0] > 0.7f && std::fabs (e.song().eqGain[0] - 0.5f) < 0.001f what: "sidecar: LOW frequency ring drag (gain untouched)"];
    const NSPoint fd = [view sidePoint: 7];
    [self drag: fd to: NSMakePoint (fd.x, fd.y - 20.0)];
    [self check: e.song().fader > 0.85f what: "sidecar: STEREO MASTER fader up"];
    e.lock(); e.play(); e.unlock();
    [self renderFor: 1.5];
    [self check: e.vuDb (0) > -40.0f what: "sidecar: VUs move while playing"];
    [self shot: "sidecar"];
    [self clickAt: [view sidePoint: 0] flags: 0];
    [self check: e.song().eqBypass what: "sidecar: EQ BYPASS on"];
    [self renderFor: 0.2];
    [self shot: "sidecar_bypassed"];
    e.lock(); e.stop(); e.unlock();
    [self clickAt: [view sidePoint: 0] flags: 0];
    e.lock();
    for (int b = 0; b < 3; ++b) { e.song().eqFreq[b] = 0.5f; e.song().eqGain[b] = 0.5f; }
    e.song().fader = 0.75f;
    e.unlock();

    // MASTER drives the M-50 preamp: push it and the OVERLOAD LED lights
    e.lock(); e.song().master = 1.0f; e.play(); e.unlock();
    bool lit = false;
    for (int i = 0; i < 100 && ! lit; ++i) { [self renderFor: 0.02]; lit = e.overload(); }
    [self check: lit what: "sidecar: MASTER pushed, OVERLOAD LED lights on the hits"];
    [self shot: "sidecar_overload"];
    e.lock(); e.stop(); e.song().master = 0.375f; e.unlock();
    [self renderFor: 0.5];
    [self check: ! e.overload() what: "sidecar: MASTER at nominal, LED out"];

    // TEMPO moves in whole BPM
    {
        const NSPoint tk = NSMakePoint (kPanelFrame + 254.0, kPanelFrame + 46.0);
        bool whole = true;
        for (int d = 1; d <= 5; ++d)
        {
            [self drag: tk to: NSMakePoint (tk.x, tk.y - 7.0 * d)];
            whole = whole && e.song().tempo == std::floor (e.song().tempo);
        }
        [self check: whole && std::strstr ([view readoutText], ".") == 0 what: "TEMPO knob: whole BPM only, no decimals in the readout"];
        e.lock(); e.song().tempo = 112.0f; e.unlock();
    }

    // inserts: a real TB plugin (TB Fooger, built by the GitHub job) on channels and the sidecar
    {
        const int found = gCore->plugins->scan();
        [self check: found > 0 || ! std::getenv ("TBDM_EXPECT_PLUGIN") what: "TB plug-ins found for the inserts (TB Fooger built for the test)"];
        if (found > 0)
        {
            const std::string file = gCore->plugins->list()[0].file;
            std::printf ("  (hosting %s)\n", file.c_str());
            e.lock(); e.stop(); e.unlock();
            [self click: [view rectForPatternSlot: 0]];
            [view setPage: kPageMixer];
            [self check: [view loadInsert: 0 slot: 0 file: file.c_str()] && gCore->live[0][0] && e.insert (0, 0) == (tbdm::InsertFx*) gCore->live[0][0]
                   what: "plugin loads on KICK insert 1"];
            [self check: [view loadInsert: 7 slot: 1 file: file.c_str()] what: "...and on HI-HAT insert 2"];
            [view toggleBypass: 7 slot: 1];
            [self check: e.song().inserts[7][1].bypass what: "HI-HAT insert 2 bypassed"];
            [self check: [view loadInsert: tbdm::kMasterInsert slot: 0 file: file.c_str()] what: "...and on the M-50 sidecar's insert 1"];
            const int lat = gCore->live[0][0]->latency();
            [self check: e.outputLatency() == lat + gCore->live[tbdm::kMasterInsert][0]->latency()
                   what: "plugin delay compensated (channels held back to the slowest, sidecar delay added)"];
            e.lock(); e.play(); e.unlock();
            std::vector<float> L (44100), R (44100);
            e.render (&L[0], &R[0], 44100);
            e.lock(); e.stop(); e.unlock();
            double en = 0.0;
            bool finite = true;
            for (size_t i = 0; i < L.size(); ++i) { en += L[i] * L[i]; finite = finite && L[i] == L[i] && R[i] == R[i]; }
            [self check: finite && en > 1e-6 what: "the pattern plays through the plugins"];
            [self shot: "mixer_inserts"];
            NSWindow* ed = [view openEditorFor: 0 slot: 0];
            [self check: ed != nil && [[[ed contentView] subviews] count] > 0 && gCore->live[0][0]->editorOpen() what: "the plugin's own TB panel opens in its window"];
            if (ed)
            {
                NSView* cv = [ed contentView];
                [cv display];
                NSBitmapImageRep* rep = [cv bitmapImageRepForCachingDisplayInRect: [cv bounds]];
                [cv cacheDisplayInRect: [cv bounds] toBitmapImageRep: rep];
                NSData* png = [rep representationUsingType: NSPNGFileType properties: [NSDictionary dictionary]];
                [png writeToFile: [NSString stringWithUTF8String: (testDir + "/insert_panel.png").c_str()] atomically: YES];
            }
            [view closeEditorFor: 0 slot: 0];
            [self pump: 0.05];
            [self check: ! gCore->live[0][0]->editorOpen() what: "closing the window closes the panel"];
            // a plugin setting survives saving and reopening the session
            PluginInsert* pi = gCore->live[0][0];
            const bool hasP = pi->paramCount() > 0;
            if (hasP) pi->setParamValue (0, 0.123);
            [self renderFor: 0.05];            // the change reaches the plugin on the audio thread
            [self check: ! hasP || std::fabs (pi->paramValue (0) - 0.123) < 2e-3 what: "a setting sent to the plugin arrives (CLAP parameter event)"];
            [self saveNow];
            tbdm::Song back;
            tbdm::SessionState bst;
            const bool ld = loadSession (gCore->sessionPath.c_str(), back, bst);
            [self check: ld && std::strcmp (back.inserts[0][0].plugin, file.c_str()) == 0 && back.inserts[7][1].bypass
                         && (! hasP || std::fabs (back.inserts[0][0].params[0] - 0.123f) < 2e-3)
                   what: "session keeps the plugins, their bypass and their settings"];
            appRemoveAllInserts (gCore);
            e.lock(); e.song() = back; e.unlock();
            appRestoreInserts (gCore);
            [self renderFor: 0.05];
            PluginInsert* pi2 = gCore->live[0][0];
            [self check: pi2 && gCore->live[7][1] && gCore->live[tbdm::kMasterInsert][0]
                         && (! hasP || std::fabs (pi2->paramValue (0) - 0.123) < 2e-3)
                   what: "reopening puts every plugin back with its settings"];
            [view setPage: kPageMixer];
            [self renderFor: 0.05];
            [self shot: "sidecar_inserts"];
            // right-click removes a plugin straight away (real right-click and Control-click)
            {
                NSRect r = [view rectForInsert: 7 slot: 1];
                NSPoint w = [view convertPoint: NSMakePoint (NSMidX (r), NSMidY (r)) toView: nil];
                NSEvent* rc = [NSEvent mouseEventWithType: NSRightMouseDown location: w modifierFlags: 0 timestamp: 0
                                             windowNumber: [[view window] windowNumber] context: nil eventNumber: 0 clickCount: 1 pressure: 1.0f];
                [view rightMouseDown: rc];
                [self check: ! gCore->live[7][1] && ! e.song().inserts[7][1].plugin[0] && gCore->live[0][0]
                       what: "right-click on HI-HAT insert 2 removes it (KICK's stays)"];
                [self clickAt: NSMakePoint (NSMidX ([view rectForInsert: 0 slot: 0]), NSMidY ([view rectForInsert: 0 slot: 0])) flags: NSControlKeyMask];
                [self check: ! gCore->live[0][0] && ! e.song().inserts[0][0].plugin[0] what: "Control-click on KICK insert 1 removes it"];
                [self check: gCore->live[tbdm::kMasterInsert][0] != 0 what: "...and the sidecar's plugin is untouched"];
            }
            [view setPage: kPageSteps];
        }
    }

    // naming a pattern
    [self click: [view rectForTab: kPageSteps]];
    [view startNamingPattern];
    [self check: [view nameField] != nil what: "NAME opens a text box over the readout"];
    [self shot: "naming"];
    [[view nameField] setStringValue: @"   Friday night 707 groove\t  "];
    [[view nameField] sendAction: [[view nameField] action] to: [[view nameField] target]];
    [self pump: 0.05];
    [self check: std::strcmp (e.song().patterns[0].name, "Friday night 707 groove") == 0 what: "Return keeps the cleaned name"];
    [self check: [view nameField] == nil what: "box closed"];
    [self click: [view rectForPatternSlot: 0]];
    [self check: std::strncmp ([view readoutText], "1   Friday night 707 groove", 27) == 0 what: "readout shows 1   name"];
    [self shot: "named"];
    [self click: [view readoutRect]];
    [self check: [view nameField] != nil && [[[view nameField] stringValue] isEqualToString: @"Friday night 707 groove"] what: "clicking the readout edits the name"];
    [[view nameField] setStringValue: @"Something else"];
    [view control: [view nameField] textView: nil doCommandBySelector: @selector (cancelOperation:)];
    [self pump: 0.05];
    [self check: std::strcmp (e.song().patterns[0].name, "Friday night 707 groove") == 0 what: "Esc keeps the old name"];

    // exports
    [view exportWav: nil];
    [view exportMidi: nil];
    NSFileManager* fm = [NSFileManager defaultManager];
    NSDictionary* wa = [fm attributesOfItemAtPath: [NSString stringWithUTF8String: (testDir + "/song.wav").c_str()] error: nil];
    NSDictionary* ma = [fm attributesOfItemAtPath: [NSString stringWithUTF8String: (testDir + "/song.mid").c_str()] error: nil];
    [self check: wa && [wa fileSize] > 100000 what: "EXPORT AUDIO wrote the stereo mix"];
    NSArray* tracks = [fm contentsOfDirectoryAtPath: [NSString stringWithUTF8String: (testDir + "/song").c_str()] error: nil];
    [self check: [tracks count] >= 3 && [tracks containsObject: @"01 KICK.wav"] what: "...and the separate tracks, 01 KICK.wav first"];
    float* d = 0; int nf = 0; double sr = 0;
    [self check: tbdm::readWav ((testDir + "/song.wav").c_str(), d, nf, sr) && sr == 48000.0 what: "...at 48 kHz"];
    delete[] d;
    [self check: ma && [ma fileSize] > 40 what: "EXPORT MIDI wrote the song"];
    [self shot: "exported"];

    // session save and reopen
    [self saveNow];
    tbdm::Song back;
    tbdm::SessionState st;
    [self check: loadSession (gCore->sessionPath.c_str(), back, st) && std::strcmp (back.patterns[0].name, "Friday night 707 groove") == 0
                 && back.numEntries == 2 && st.page == kPageSteps
           what: "session saved and reopened"];

    // scaling: the window at 70 %, the panel still answers at the right places
    [window setContentSize: NSMakeSize (std::floor (kViewWidth * 0.7), std::floor (kViewHeight * 0.7))];
    [self check: std::fabs ([view bounds].size.width - kViewWidth) < 0.5 && std::fabs ([view frame].size.width - std::floor (kViewWidth * 0.7)) < 1.0
           what: "window at 70 %: the panel keeps its own coordinates"];
    [self click: [view rectForTab: kPagePads]];
    [self check: [view page] == kPagePads what: "...and a click on PADS still lands"];
    [self shot: "scaled_70"];
    [window setContentSize: NSMakeSize (std::floor (kViewWidth * 1.3), std::floor (kViewHeight * 1.3))];
    [self click: [view rectForTab: kPageSteps]];
    [self check: [view page] == kPageSteps what: "window at 130 %: a click on STEPS lands"];

    std::printf (failures ? "\n%d FAILED\n" : "\nAll panel tests passed\n", failures);
    [view closeAllEditors];
    appRemoveAllInserts (gCore);
    [view shutdown];
    std::fflush (stdout);
    std::exit (failures ? 1 : 0);
}

@end

//==============================================================================

int main (int argc, char** argv)
{
    NSAutoreleasePool* pool = [[NSAutoreleasePool alloc] init];
    AppCore* core = new AppCore();
    gCore = core;
    TBDrumMachineApp* del = [[TBDrumMachineApp alloc] init];
    for (int i = 1; i + 1 < argc; ++i)
        if (std::strcmp (argv[i], "--selftest") == 0)
        {
            core->testMode = true;
            core->testExportDir = argv[i + 1];
            [del setTestDir: argv[i + 1]];
            std::string sup = std::string (argv[i + 1]) + "/support";
            setenv ("TBDM_SUPPORT_DIR", sup.c_str(), 1);
        }
    NSApplication* app = [NSApplication sharedApplication];
    [app setActivationPolicy: core->testMode ? NSApplicationActivationPolicyAccessory : NSApplicationActivationPolicyRegular];
    [app setDelegate: del];
    [app run];
    [pool release];
    return 0;
}
