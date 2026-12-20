// PluginHost.mm
// Loading, running and showing the user's TB CLAP plugins inside TB Drum
// Machine (2026 MAC build). macOS 11 and later; manual retain/release.

#import <Cocoa/Cocoa.h>
#include <pthread.h>

#include "PluginHost.h"
#include "AppCore.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <set>

using namespace tbdm;

namespace
{
    bool* gDirty = 0;
    std::set<PluginInsert*> gAlive;                // instances that still exist (main thread)
    thread_local bool tInProcess = false;

    struct Library
    {
        CFBundleRef bundle;
        const clap_plugin_entry_t* entry;
        const clap_plugin_factory_t* factory;
    };
    std::map<std::string, Library> gLibraries;     // bundles stay loaded once opened

    Library* openLibrary (const std::string& path)
    {
        std::map<std::string, Library>::iterator it = gLibraries.find (path);
        if (it != gLibraries.end()) return it->second.factory ? &it->second : 0;
        Library lib = { 0, 0, 0 };
        CFURLRef url = CFURLCreateFromFileSystemRepresentation (0, (const UInt8*) path.c_str(), (CFIndex) path.size(), true);
        if (url)
        {
            CFBundleRef b = CFBundleCreate (0, url);
            CFRelease (url);
            if (b && CFBundleLoadExecutable (b))
            {
                const clap_plugin_entry_t* e = (const clap_plugin_entry_t*) CFBundleGetDataPointerForName (b, CFSTR ("clap_entry"));
                if (e && clap_version_is_compatible (e->clap_version) && e->init && e->init (path.c_str()))
                {
                    lib.bundle = b;
                    lib.entry = e;
                    lib.factory = (const clap_plugin_factory_t*) e->get_factory (CLAP_PLUGIN_FACTORY_ID);
                }
            }
            else if (b) CFRelease (b);
        }
        gLibraries[path] = lib;                     // a failed one isn't tried again until rescan
        return lib.factory ? &gLibraries[path] : 0;
    }

    bool startsWithTB (const std::string& s)
    {
        return s.size() > 2 && (s[0] == 'T' || s[0] == 't') && (s[1] == 'B' || s[1] == 'b');
    }

    bool hasFeature (const clap_plugin_descriptor_t* d, const char* f)
    {
        if (! d->features) return false;
        for (const char* const* p = d->features; *p; ++p)
            if (! std::strcmp (*p, f)) return true;
        return false;
    }

    bool isMain() { return pthread_main_np() != 0 && ! tInProcess; }
}

void appSetHostDirtyFlag (bool* dirty) { gDirty = dirty; }

//==============================================================================
// Host side of CLAP

struct HostGlue
{
    static PluginInsert* self (const clap_host_t* h) { return h ? (PluginInsert*) h->host_data : 0; }

    static void requestRestart (const clap_host_t*) {}
    static void requestProcess (const clap_host_t*) {}       // the engine always runs the inserts
    static void requestCallback (const clap_host_t* h)
    {
        PluginInsert* p = self (h);
        dispatch_async (dispatch_get_main_queue(), ^{
            if (gAlive.count (p) && p->plugin && p->plugin->on_main_thread) p->plugin->on_main_thread (p->plugin);
        });
    }

    // params
    static void pRescan (const clap_host_t*, clap_param_rescan_flags) {}
    static void pClear (const clap_host_t*, clap_id, clap_param_clear_flags) {}
    static void pRequestFlush (const clap_host_t*) {}         // drained on the next block

    // latency
    static void latChanged (const clap_host_t* h)
    {
        PluginInsert* p = self (h);
        if (p) p->refreshLatency();
    }

    // gui
    static void gHintsChanged (const clap_host_t*) {}
    static bool gRequestResize (const clap_host_t* h, uint32_t w, uint32_t hgt)
    {
        PluginInsert* p = self (h);
        if (! p || ! p->window) return false;
        NSWindow* win = (NSWindow*) p->window;
        [win setContentSize: NSMakeSize ((CGFloat) w, (CGFloat) hgt)];
        if (p->gui && p->gui->set_size) p->gui->set_size (p->plugin, w, hgt);
        return true;
    }
    static bool gRequestShow (const clap_host_t*) { return false; }
    static bool gRequestHide (const clap_host_t*) { return false; }
    static void gClosed (const clap_host_t*, bool) {}

    // thread check
    static bool tMain (const clap_host_t*) { return isMain(); }
    static bool tAudio (const clap_host_t*) { return ! isMain(); }

    // state
    static void sMarkDirty (const clap_host_t*) { if (gDirty) *gDirty = true; }

    // audio ports
    static bool apFlagSupported (const clap_host_t*, uint32_t) { return false; }
    static void apRescan (const clap_host_t*, uint32_t) {}

    static const void* getExtension (const clap_host_t*, const char* id)
    {
        static const clap_host_params_t params = { &pRescan, &pClear, &pRequestFlush };
        static const clap_host_latency_t latency = { &latChanged };
        static const clap_host_gui_t gui = { &gHintsChanged, &gRequestResize, &gRequestShow, &gRequestHide, &gClosed };
        static const clap_host_thread_check_t threads = { &tMain, &tAudio };
        static const clap_host_state_t state = { &sMarkDirty };
        static const clap_host_audio_ports_t ports = { &apFlagSupported, &apRescan };
        if (! id) return 0;
        if (! std::strcmp (id, CLAP_EXT_PARAMS)) return &params;
        if (! std::strcmp (id, CLAP_EXT_LATENCY)) return &latency;
        if (! std::strcmp (id, CLAP_EXT_GUI)) return &gui;
        if (! std::strcmp (id, CLAP_EXT_THREAD_CHECK)) return &threads;
        if (! std::strcmp (id, CLAP_EXT_STATE)) return &state;
        if (! std::strcmp (id, CLAP_EXT_AUDIO_PORTS)) return &ports;
        return 0;
    }

    // event lists
    static uint32_t inSize (const clap_input_events_t* l) { return (uint32_t) ((PluginInsert*) l->ctx)->numEvents; }
    static const clap_event_header_t* inGet (const clap_input_events_t* l, uint32_t i)
    {
        PluginInsert* p = (PluginInsert*) l->ctx;
        return i < (uint32_t) p->numEvents ? &p->events[i].header : 0;
    }
    static bool outPush (const clap_output_events_t*, const clap_event_header_t* e)
    {
        // a knob moved on the plugin's own panel: the session needs saving
        if (e && e->space_id == CLAP_CORE_EVENT_SPACE_ID
              && (e->type == CLAP_EVENT_PARAM_VALUE || e->type == CLAP_EVENT_PARAM_GESTURE_END) && gDirty)
            *gDirty = true;
        return true;
    }
};

//==============================================================================
// Registry

int PluginRegistry::scan()
{
    plugins.clear();
    gLibraries.clear();       // (bundles already loaded stay loaded in the process)
    std::vector<std::string> dirs;
    const char* env = std::getenv ("TBDM_CLAP_PATH");
    if (env && *env) dirs.push_back (env);
    dirs.push_back ("/Library/Audio/Plug-Ins/CLAP");
    dirs.push_back (std::string ([NSHomeDirectory() UTF8String]) + "/Library/Audio/Plug-Ins/CLAP");
    NSFileManager* fm = [NSFileManager defaultManager];
    for (size_t d = 0; d < dirs.size(); ++d)
    {
        NSArray* items = [fm contentsOfDirectoryAtPath: [NSString stringWithUTF8String: dirs[d].c_str()] error: nil];
        NSArray* sorted = [items sortedArrayUsingSelector: @selector (localizedCaseInsensitiveCompare:)];
        for (NSUInteger i = 0; i < [sorted count]; ++i)
        {
            NSString* n = [sorted objectAtIndex: i];
            if (! [[[n pathExtension] lowercaseString] isEqualToString: @"clap"]) continue;
            const std::string file = [n UTF8String];
            if (! startsWithTB (file)) continue;                 // the user's own plugins only
            bool dup = false;
            for (size_t k = 0; k < plugins.size(); ++k) dup = dup || plugins[k].file == file;
            if (dup) continue;
            TBPluginInfo info;
            info.file = file;
            info.path = dirs[d] + "/" + file;
            info.name = [[n stringByDeletingPathExtension] UTF8String];
            info.numParams = 0;
            Library* lib = openLibrary (info.path);
            if (! lib || lib->factory->get_plugin_count (lib->factory) < 1) continue;
            const clap_plugin_descriptor_t* desc = lib->factory->get_plugin_descriptor (lib->factory, 0);
            if (! desc || ! desc->id) continue;
            if (hasFeature (desc, CLAP_PLUGIN_FEATURE_INSTRUMENT) && ! hasFeature (desc, CLAP_PLUGIN_FEATURE_AUDIO_EFFECT)) continue;
            info.id = desc->id;
            plugins.push_back (info);
        }
    }
    return (int) plugins.size();
}

const TBPluginInfo* PluginRegistry::find (const char* file) const
{
    for (size_t i = 0; i < plugins.size(); ++i)
        if (plugins[i].file == file) return &plugins[i];
    return 0;
}

const clap_plugin_factory_t* PluginRegistry::factoryFor (const TBPluginInfo& info)
{
    Library* lib = openLibrary (info.path);
    return lib ? lib->factory : 0;
}

//==============================================================================
// One instance

PluginInsert::PluginInsert()
    : window (0), plugin (0), gui (0), params (0), latencyExt (0), inChannels (2), outChannels (2), lat (0),
      started (false), editing (false), guiCreated (false), active (false), steady (0), pendingAny (false), numEvents (0)
{
    std::memset (&host, 0, sizeof (host));
    host.clap_version = CLAP_VERSION;
    host.host_data = this;
    host.name = "TB Drum Machine";
    host.vendor = "TB";
    host.url = "";
    host.version = "1.0";
    host.get_extension = &HostGlue::getExtension;
    host.request_restart = &HostGlue::requestRestart;
    host.request_process = &HostGlue::requestProcess;
    host.request_callback = &HostGlue::requestCallback;
    for (int i = 0; i < kMaxInsertParams; ++i) { pendingSet[i] = false; pendingVal[i] = 0.0; }
}

PluginInsert* PluginInsert::create (PluginRegistry& reg, const char* file, double sampleRate)
{
    const TBPluginInfo* info = reg.find (file);
    if (! info) return 0;
    const clap_plugin_factory_t* f = reg.factoryFor (*info);
    if (! f) return 0;
    PluginInsert* v = new PluginInsert();
    v->pluginFile = info->file;
    v->pluginName = info->name;
    v->plugin = f->create_plugin (f, &v->host, info->id.c_str());
    if (! v->plugin || ! v->plugin->init (v->plugin)) { if (v->plugin) v->plugin->destroy (v->plugin); v->plugin = 0; delete v; return 0; }
    gAlive.insert (v);
    const clap_plugin_t* p = v->plugin;
    v->params = (const clap_plugin_params_t*) p->get_extension (p, CLAP_EXT_PARAMS);
    v->latencyExt = (const clap_plugin_latency_t*) p->get_extension (p, CLAP_EXT_LATENCY);
    v->gui = (const clap_plugin_gui_t*) p->get_extension (p, CLAP_EXT_GUI);
    // stereo (or mono) main ports
    const clap_plugin_audio_ports_t* ports = (const clap_plugin_audio_ports_t*) p->get_extension (p, CLAP_EXT_AUDIO_PORTS);
    if (ports)
    {
        clap_audio_port_info_t pi;
        if (ports->count (p, true) < 1 || ports->count (p, false) < 1) { delete v; return 0; }
        if (ports->get (p, 0, true, &pi)) v->inChannels = pi.channel_count >= 2 ? 2 : 1;
        if (ports->get (p, 0, false, &pi)) v->outChannels = pi.channel_count >= 2 ? 2 : 1;
    }
    if (v->params)
    {
        const uint32_t n = v->params->count (p);
        for (uint32_t i = 0; i < n && i < (uint32_t) kMaxInsertParams; ++i)
        {
            clap_param_info_t pinfo;
            if (! v->params->get_info (p, i, &pinfo)) break;
            v->ids.push_back (pinfo.id);
            v->pmin.push_back (pinfo.min_value);
            v->pmax.push_back (pinfo.max_value);
        }
    }
    if (! p->activate (p, sampleRate, 1, (uint32_t) kMaxBlock)) { delete v; return 0; }
    v->active = true;
    v->refreshLatency();
    return v;
}

PluginInsert::~PluginInsert()
{
    closeEditor();
    if (plugin)
    {
        if (started && plugin->stop_processing) plugin->stop_processing (plugin);
        if (active) plugin->deactivate (plugin);
        plugin->destroy (plugin);
        plugin = 0;
    }
    gAlive.erase (this);
}

void PluginInsert::refreshLatency()
{
    int d = latencyExt ? (int) latencyExt->get (plugin) : 0;
    lat = d < 0 ? 0 : (d >= kMaxInsertLatency ? kMaxInsertLatency - 1 : d);
}

void PluginInsert::process (float* L, float* R, int n)
{
    if (! plugin || n <= 0) return;
    if (n > kMaxBlock) n = kMaxBlock;
    tInProcess = true;
    if (! started) started = plugin->start_processing ? plugin->start_processing (plugin) : true;
    // settings sent from the main thread go in as parameter events
    numEvents = 0;
    if (pendingAny.load() && pendingLock.try_lock())
    {
        for (int i = 0; i < (int) ids.size(); ++i)
        {
            if (! pendingSet[i]) continue;
            clap_event_param_value_t& e = events[numEvents++];
            std::memset (&e, 0, sizeof (e));
            e.header.size = sizeof (e);
            e.header.time = 0;
            e.header.space_id = CLAP_CORE_EVENT_SPACE_ID;
            e.header.type = CLAP_EVENT_PARAM_VALUE;
            e.param_id = ids[i];
            e.note_id = -1; e.port_index = -1; e.channel = -1; e.key = -1;
            e.value = pmin[i] + pendingVal[i] * (pmax[i] - pmin[i]);
            pendingSet[i] = false;
        }
        pendingAny.store (false);
        pendingLock.unlock();
    }
    clap_input_events_t inEv = { this, &HostGlue::inSize, &HostGlue::inGet };
    clap_output_events_t outEv = { this, &HostGlue::outPush };
    float* ins[2] = { L, R };
    float* outs[2] = { outL, outR };
    clap_audio_buffer_t ib, ob;
    std::memset (&ib, 0, sizeof (ib));
    std::memset (&ob, 0, sizeof (ob));
    ib.data32 = ins;  ib.channel_count = (uint32_t) inChannels;
    ob.data32 = outs; ob.channel_count = (uint32_t) outChannels;
    clap_process_t pr;
    std::memset (&pr, 0, sizeof (pr));
    pr.steady_time = steady;
    pr.frames_count = (uint32_t) n;
    pr.transport = 0;
    pr.audio_inputs = &ib;  pr.audio_inputs_count = 1;
    pr.audio_outputs = &ob; pr.audio_outputs_count = 1;
    pr.in_events = &inEv;
    pr.out_events = &outEv;
    const clap_process_status st = plugin->process (plugin, &pr);
    steady += n;
    tInProcess = false;
    if (st == CLAP_PROCESS_ERROR) return;        // leave the dry signal
    std::memcpy (L, outL, sizeof (float) * (size_t) n);
    std::memcpy (R, outChannels >= 2 ? outR : outL, sizeof (float) * (size_t) n);
}

double PluginInsert::paramValue (int i) const
{
    if (i < 0 || i >= (int) ids.size()) return 0.0;
    {
        std::lock_guard<std::mutex> g (pendingLock);
        if (pendingSet[i]) return pendingVal[i];
    }
    double v = 0.0;
    if (! params || ! params->get_value (plugin, ids[i], &v)) return 0.0;
    const double span = pmax[i] - pmin[i];
    double t = span != 0.0 ? (v - pmin[i]) / span : 0.0;
    if (! (t == t)) t = 0.0;
    return t < 0.0 ? 0.0 : (t > 1.0 ? 1.0 : t);
}

void PluginInsert::setParamValue (int i, double v)
{
    if (i < 0 || i >= (int) ids.size() || ! (v == v)) return;
    std::lock_guard<std::mutex> g (pendingLock);
    pendingVal[i] = v < 0.0 ? 0.0 : (v > 1.0 ? 1.0 : v);
    pendingSet[i] = true;
    pendingAny.store (true);
}

void PluginInsert::setState (const InsertState& st)
{
    const int n = st.numParams < paramCount() ? st.numParams : paramCount();
    for (int i = 0; i < n && i < kMaxInsertParams; ++i) setParamValue (i, st.params[i]);
}

void PluginInsert::getState (InsertState& st) const
{
    std::memset (st.plugin, 0, sizeof (st.plugin));
    std::strncpy (st.plugin, pluginFile.c_str(), sizeof (st.plugin) - 1);
    st.numParams = paramCount();
    for (int i = 0; i < st.numParams; ++i) st.params[i] = (float) paramValue (i);
}

bool PluginInsert::hasEditor() const
{
    return plugin && gui && gui->is_api_supported && gui->is_api_supported (plugin, CLAP_WINDOW_API_COCOA, false);
}

bool PluginInsert::editorSize (int& w, int& h)
{
    if (! hasEditor()) return false;
    if (! guiCreated) guiCreated = gui->create (plugin, CLAP_WINDOW_API_COCOA, false);
    if (! guiCreated) return false;
    uint32_t cw = 0, ch = 0;
    if (! gui->get_size (plugin, &cw, &ch)) return false;
    w = (int) cw;
    h = (int) ch;
    return w > 0 && h > 0;
}

bool PluginInsert::openEditor (void* parent)
{
    if (! hasEditor() || ! parent) return false;
    if (editing) closeEditor();
    if (! guiCreated) guiCreated = gui->create (plugin, CLAP_WINDOW_API_COCOA, false);
    if (! guiCreated) return false;
    clap_window_t w;
    w.api = CLAP_WINDOW_API_COCOA;
    w.cocoa = parent;
    if (! gui->set_parent (plugin, &w)) { gui->destroy (plugin); guiCreated = false; return false; }
    if (gui->show) gui->show (plugin);
    editing = true;
    return true;
}

void PluginInsert::closeEditor()
{
    if (! plugin || ! gui) return;
    if (editing && gui->hide) gui->hide (plugin);
    if (guiCreated) gui->destroy (plugin);
    guiCreated = false;
    editing = false;
}

//==============================================================================
// The app's inserts

namespace
{
    class Factory : public InsertFactory
    {
    public:
        explicit Factory (AppCore* c) : core (c) {}
        InsertFx* create (const InsertState& st, int, int, double rate)
        {
            PluginInsert* v = PluginInsert::create (*core->plugins, st.plugin, rate);
            if (v) v->setState (st);
            return v;
        }
        void destroy (InsertFx* f) { delete (PluginInsert*) f; }
    private:
        AppCore* core;
    };
}

bool appLoadInsert (AppCore* c, int ch, int slot, const char* file)
{
    PluginInsert* v = PluginInsert::create (*c->plugins, file, c->engine.sampleRate());
    if (! v) return false;
    PluginInsert* old = c->live[ch][slot];
    InsertState st;
    st.clear();
    v->getState (st);
    c->engine.lock();
    st.bypass = false;
    c->engine.song().inserts[ch][slot] = st;
    c->engine.setInsert (ch, slot, v);
    c->engine.unlock();
    c->live[ch][slot] = v;
    delete old;
    c->dirty = true;
    return true;
}

void appRemoveInsert (AppCore* c, int ch, int slot)
{
    PluginInsert* old = c->live[ch][slot];
    c->engine.lock();
    c->engine.setInsert (ch, slot, 0);
    c->engine.song().inserts[ch][slot].clear();
    c->engine.unlock();
    c->live[ch][slot] = 0;
    delete old;
    c->dirty = true;
}

void appSyncInsertStates (AppCore* c)
{
    for (int ch = 0; ch < kInsertChannels; ++ch)
        for (int k = 0; k < kNumInsertSlots; ++k)
        {
            PluginInsert* v = c->live[ch][k];
            if (! v) continue;
            InsertState st;
            st.clear();
            v->getState (st);
            c->engine.lock();
            st.bypass = c->engine.song().inserts[ch][k].bypass;
            c->engine.song().inserts[ch][k] = st;
            c->engine.unlock();
        }
}

void appRemoveAllInserts (AppCore* c)
{
    for (int ch = 0; ch < kInsertChannels; ++ch)
        for (int k = 0; k < kNumInsertSlots; ++k)
        {
            PluginInsert* old = c->live[ch][k];
            if (! old) continue;
            c->engine.lock();
            c->engine.setInsert (ch, k, 0);
            c->engine.unlock();
            c->live[ch][k] = 0;
            delete old;
        }
}

void appRestoreInserts (AppCore* c)
{
    appRemoveAllInserts (c);
    for (int ch = 0; ch < kInsertChannels; ++ch)
        for (int k = 0; k < kNumInsertSlots; ++k)
        {
            const InsertState st = c->engine.song().inserts[ch][k];
            if (! st.plugin[0]) continue;
            // a plugin that isn't installed keeps its saved settings, so nothing is lost
            PluginInsert* v = PluginInsert::create (*c->plugins, st.plugin, c->engine.sampleRate());
            if (! v) continue;
            v->setState (st);
            c->engine.lock();
            c->engine.setInsert (ch, k, v);
            c->engine.unlock();
            c->live[ch][k] = v;
        }
}

InsertFactory* appInsertFactory (AppCore* c)
{
    static Factory* f = 0;
    if (! f) f = new Factory (c);
    return f;
}
