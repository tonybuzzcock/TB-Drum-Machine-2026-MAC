// PluginHost.h
// TB Drum Machine (2026 MAC) hosts the user's own TB plugins as CLAP on its
// channel and sidecar inserts. Only effects whose file names start with "TB"
// are listed; instruments (TB Synth) are left out.

#ifndef TBDM_PLUGINHOST_H
#define TBDM_PLUGINHOST_H

#include "../Engine/Engine.h"
#include "../Engine/Export.h"
#include "clap/clap.h"

#include <atomic>
#include <mutex>
#include <string>
#include <vector>

struct AppCore;

struct TBPluginInfo
{
    std::string file;       // bundle file name, e.g. "TB Fooger Ring Mod.clap" (what sessions save)
    std::string path;       // full path
    std::string name;       // shown in menus, e.g. "TB Fooger Ring Mod"
    std::string id;         // CLAP plugin id
    int numParams;
};

class PluginRegistry
{
public:
    // Looks in /Library/Audio/Plug-Ins/CLAP and ~/Library/Audio/Plug-Ins/CLAP (and
    // $TBDM_CLAP_PATH first, for tests); returns how many TB effects it found.
    int scan();
    const std::vector<TBPluginInfo>& list() const { return plugins; }
    const TBPluginInfo* find (const char* file) const;
    const clap_plugin_factory_t* factoryFor (const TBPluginInfo& info);
private:
    std::vector<TBPluginInfo> plugins;
};

// One plugin instance on an insert slot
class PluginInsert : public tbdm::InsertFx
{
public:
    static PluginInsert* create (PluginRegistry& reg, const char* file, double sampleRate);
    ~PluginInsert();

    void process (float* L, float* R, int n);      // audio thread (or an export)
    int latency() const { return lat; }

    void setState (const tbdm::InsertState& st);   // its settings from a saved slot
    void getState (tbdm::InsertState& st) const;   // its settings into a slot (plugin name too)

    int paramCount() const { return (int) ids.size(); }
    double paramValue (int i) const;               // 0..1 (a value still on its way counts)
    void setParamValue (int i, double v);          // 0..1, reaches the plugin on its next block

    // the plugin's own panel
    bool hasEditor() const;
    bool editorSize (int& w, int& h);
    bool openEditor (void* parentNSView);
    void closeEditor();
    bool editorOpen() const { return editing; }

    const std::string& file() const { return pluginFile; }
    const std::string& name() const { return pluginName; }

    // editor window to resize when the plugin asks (set by the panel)
    void* window;

    // used by the host callbacks
    const clap_plugin_t* plugin;
    const clap_plugin_gui_t* gui;
    void refreshLatency();

private:
    PluginInsert();
    clap_host_t host;
    const clap_plugin_params_t* params;
    const clap_plugin_latency_t* latencyExt;
    std::vector<clap_id> ids;
    std::vector<double> pmin, pmax;
    int inChannels, outChannels;
    int lat;
    bool started, editing, guiCreated, active;
    int64_t steady;
    std::string pluginFile, pluginName;

    mutable std::mutex pendingLock;
    std::atomic<bool> pendingAny;
    double pendingVal[tbdm::kMaxInsertParams];
    bool pendingSet[tbdm::kMaxInsertParams];
    clap_event_param_value_t events[tbdm::kMaxInsertParams];
    int numEvents;

    float outL[tbdm::kMaxBlock], outR[tbdm::kMaxBlock];
    friend struct HostGlue;
};

// The app's insert handling (all on the main thread)
bool appLoadInsert (AppCore* c, int ch, int slot, const char* file);   // replaces what's there
void appRemoveInsert (AppCore* c, int ch, int slot);
void appSyncInsertStates (AppCore* c);      // live settings -> song (before saving, exporting)
void appRestoreInserts (AppCore* c);         // song -> live instances (after opening a session)
void appRemoveAllInserts (AppCore* c);
tbdm::InsertFactory* appInsertFactory (AppCore* c);
void appSetHostDirtyFlag (bool* dirty);      // set when a plugin's knob is moved

#endif
