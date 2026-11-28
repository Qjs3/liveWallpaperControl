pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Common
import qs.Services
import qs.Widgets
import qs.DCommon.Common as DCommon
import qs.DCommon.Widgets
import qs.Modules.Plugins

PluginComponent {
    id: root

    readonly property string socketPath: (Quickshell.env("TMPDIR") || "/tmp") + "/linux-wallpaperengine-gui.sock"
    readonly property string configPath: (Quickshell.env("HOME") || "") + "/.config/linux-wallpaperengine-gui/config.json"

    // Last snapshot of the GUI state.
    property var guiConfig: null
    property var library: ({})
    property var connectedScreens: []
    property var items: []
    property string currentId: ""
    property string currentTitle: ""
    property int currentIndex: -1
    property bool configHasWallpaper: false
    property bool engineRunning: false
    property bool guiAvailable: false
    property bool busy: false
    property bool refreshing: false
    property bool refreshingLibrary: false
    property int _refreshFailures: 0
    property string lastError: ""
    property string searchText: ""

    readonly property bool isEnabled: sharedEnabled.value === true
    readonly property real detailPageHeight: Theme.spacingM * 2
        + Theme.iconSize * 2
        + Theme.spacingS * 4
        + (Theme.iconSize * 2 + Theme.spacingXL)
        + Theme.iconSize * 2
        + Theme.fieldHeight
        + Theme.listItemHeight * 4

    property bool _destroyed: false
    property var _alive: ({ value: true })
    property bool _wasLinked: false
    property var _pending: ({})
    property var _outbox: []
    property int _nextId: 1
    property var _refreshCallbacks: []

    PluginGlobalVar {
        id: sharedEnabled
        varName: "enabled"
        defaultValue: false
    }

    PluginGlobalVar {
        id: sharedTitle
        varName: "title"
        defaultValue: ""
    }

    PluginGlobalVar {
        id: sharedGui
        varName: "gui"
        defaultValue: false
    }

    readonly property var filteredItems: {
        const query = searchText.trim().toLowerCase()
        if (!query)
            return items;
        return items.filter(function (item) {
            return item.title.toLowerCase().indexOf(query) !== -1 || item.id.indexOf(query) !== -1;
        });
    }

    readonly property string positionLabel: {
        if (items.length === 0 || currentIndex < 0)
            return "";
        return I18n.trFor("liveWallpaperControl", "%1 of %2").arg(currentIndex + 1).arg(items.length);
    }

    readonly property string statusText: {
        if (!guiAvailable)
            return I18n.trFor("liveWallpaperControl", "linux-wallpaperengine-gui is not running");
        if (busy)
            return I18n.trFor("liveWallpaperControl", "Switching...");
        if (!isEnabled)
            return I18n.trFor("liveWallpaperControl", "Off");
        return currentTitle || I18n.trFor("liveWallpaperControl", "On");
    }

    // ---------------------------------------------------------------------
    // Control Center tile
    // ---------------------------------------------------------------------

    ccWidgetIcon: "wallpaper"
    ccWidgetPrimaryText: I18n.trFor("liveWallpaperControl", "Live Wallpaper")
    ccWidgetSecondaryText: {
        if (busy)
            return I18n.trFor("liveWallpaperControl", "Switching...");
        if (!sharedGui.value)
            return I18n.trFor("liveWallpaperControl", "GUI not running");
        if (!isEnabled)
            return I18n.trFor("liveWallpaperControl", "Off");
        return sharedTitle.value || I18n.trFor("liveWallpaperControl", "On");
    }
    ccWidgetIsActive: isEnabled
    ccWidgetIsToggle: true
    ccDetailHeight: detailPageHeight

    onCcWidgetToggled: toggle()
    onCcWidgetExpanded: refresh()

    // ---------------------------------------------------------------------
    // Lifecycle
    // ---------------------------------------------------------------------

    Timer {
        id: initialRefresh
        interval: 120
        repeat: false
        running: true
        onTriggered: {
            root._loadCache();
            root.refresh();
            if (root.items.length > 0)
                root._scheduleStartupRefresh();
        }
    }

    Timer {
        id: configWatchDebounce
        interval: 500
        repeat: false
        onTriggered: root.refresh()
    }

    Timer {
        id: connectTimer
        interval: 1500
        repeat: false
        onTriggered: root._fail(I18n.trFor("liveWallpaperControl", "linux-wallpaperengine-gui is not running"))
    }

    Timer {
        id: requestTimer
        interval: 6000
        repeat: false
        onTriggered: root._fail(I18n.trFor("liveWallpaperControl", "linux-wallpaperengine-gui did not respond"))
    }

    Timer {
        id: settleTimer
        interval: 500
        repeat: false
        onTriggered: {
            root.busy = false;
            root.refresh();
        }
    }

    Timer {
        id: retryTimer
        interval: 700
        repeat: false
        onTriggered: root.refresh()
    }

    Timer {
        id: startupRefreshTimer
        interval: 900
        repeat: false
        onTriggered: root.refreshLibrary(true)
    }

    FileView {
        path: "file://" + root.configPath
        watchChanges: true
        printErrors: false
        onFileChanged: configWatchDebounce.restart()
    }

    // ---------------------------------------------------------------------
    // GUI socket (newline-delimited JSON-RPC)
    // ---------------------------------------------------------------------

    DCommon.DSocket {
        id: gui
        path: root.socketPath
        connected: false
        reconnectBaseMs: 300
        reconnectMaxMs: 2000

        onConnectionStateChanged: {
            if (linkUp) {
                root._wasLinked = true;
                connectTimer.stop();
                requestTimer.restart();
                root._flush();
            } else if (root._wasLinked) {
                root._wasLinked = false;
                if (Object.keys(root._pending).length > 0)
                    root._fail(I18n.trFor("liveWallpaperControl", "linux-wallpaperengine-gui is not running"));
            }
        }

        parser: SplitParser {
            onRead: line => root._handleLine(line)
        }
    }

    function _rpc(method, params, callback) {
        if (_destroyed)
            return;
        const id = _nextId++;
        _pending[id] = callback;
        _outbox.push({
            id: id,
            method: method,
            params: params || {}
        });
        if (gui.linkUp) {
            connectTimer.stop();
            requestTimer.restart();
            _flush();
        } else {
            connectTimer.restart();
            if (!gui.connected)
                gui.connected = true;
        }
    }

    function _flush() {
        while (_outbox.length > 0) {
            const request = _outbox.shift();
            gui.send(JSON.stringify(request));
        }
    }

    function _handleLine(line) {
        if (!line || line.length === 0)
            return;
        let message;
        try {
            message = JSON.parse(line);
        } catch (e) {
            return;
        }
        if (message.id === undefined)
            return; // log/event line from the GUI backend
        const callback = _pending[message.id];
        if (!callback)
            return;
        delete _pending[message.id];
        requestTimer.restart();
        if (message.error)
            callback(String(message.error), null);
        else
            callback(null, message.result);
        if (Object.keys(_pending).length === 0 && _outbox.length === 0)
            _close();
    }

    function _close() {
        connectTimer.stop();
        requestTimer.stop();
        _wasLinked = false;
        if (gui.connected)
            gui.connected = false;
    }

    function _fail(message) {
        connectTimer.stop();
        requestTimer.stop();
        _wasLinked = false;
        const pending = _pending;
        _pending = ({});
        _outbox = [];
        if (gui.connected)
            gui.connected = false;
        const ids = Object.keys(pending);
        for (let i = 0; i < ids.length; ++i) {
            const callback = pending[ids[i]];
            if (typeof callback === "function")
                callback(message, null);
        }
    }

    // ---------------------------------------------------------------------
    // Snapshot / refresh
    // ---------------------------------------------------------------------

    function refresh(callback) {
        if (callback)
            _refreshCallbacks.push(callback);
        if (refreshing)
            return;
        refreshing = true;
        const needLibrary = items.length === 0;
        const result = {
            config: null,
            library: null,
            screens: null,
            selected: null,
            engines: 0
        };
        let remaining = needLibrary ? 4 : 3;
        let failed = false;

        function finish() {
            remaining--;
            if (remaining > 0)
                return;
            refreshing = false;
            root._applySnapshot(result, failed);
            const callbacks = root._refreshCallbacks;
            root._refreshCallbacks = [];
            for (let i = 0; i < callbacks.length; ++i)
                callbacks[i]();
        }

        _rpc("get-config", {}, function (error, value) {
            if (error)
                failed = true;
            else
                result.config = value;
            finish();
        });
        if (needLibrary) {
            _rpc("load-wallpapers", {}, function (error, value) {
                if (error) {
                    failed = true;
                } else {
                    result.library = value.wallpapers || {};
                    result.selected = value.selectedWallpaper || null;
                }
                finish();
            });
        }
        _rpc("get-screens", {}, function (error, value) {
            if (error)
                failed = true;
            else
                result.screens = value.screens || [];
            finish();
        });
        countEngines(function (count) {
            result.engines = count;
            finish();
        });
    }

    function _applySnapshot(result, failed) {
        if (_destroyed)
            return;

        engineRunning = result.engines > 0;
        const hasLibrary = result.library !== null;

        if (failed || !result.config || !result.screens || (!hasLibrary && items.length === 0)) {
            _refreshFailures++;
            if (items.length > 0 && _refreshFailures < 2) {
                retryTimer.restart();
                return;
            }
            guiAvailable = false;
            lastError = I18n.trFor("liveWallpaperControl", "linux-wallpaperengine-gui is not running");
            return;
        }

        _refreshFailures = 0;
        guiAvailable = true;
        lastError = "";
        guiConfig = result.config;
        connectedScreens = result.screens;
        if (hasLibrary) {
            library = result.library;
            items = _buildItems(result.library);
            _saveLibraryCache();
            if (pluginService && pluginId)
                pluginService.setGlobalVar(pluginId, "sessionRefreshed", true);
        }

        const fromConfig = _configWallpaperId(result.config, result.screens);
        configHasWallpaper = fromConfig !== "";
        currentId = fromConfig;
        if (!currentId && result.selected && result.selected.folderName)
            currentId = result.selected.folderName;
        if (!currentId && items.length > 0)
            currentId = items[0].id;

        currentIndex = -1;
        for (let i = 0; i < items.length; ++i) {
            if (items[i].id === currentId) {
                currentIndex = i;
                break;
            }
        }
        currentTitle = currentIndex >= 0 ? items[currentIndex].title : "";
        _rememberSelection();
        _publishShared();
    }

    function _publishShared() {
        if (!pluginService || !pluginId)
            return;
        pluginService.setGlobalVar(pluginId, "enabled", engineRunning);
        pluginService.setGlobalVar(pluginId, "title", currentTitle);
        pluginService.setGlobalVar(pluginId, "gui", guiAvailable);
    }

    function _loadCache() {
        if (items.length > 0 || !pluginService || !pluginId)
            return;
        const cached = pluginService.loadPluginState(pluginId, "wallpaperCache", null);
        if (!Array.isArray(cached) || cached.length === 0)
            return;
        const clean = cached.filter(function (entry) {
            return entry && typeof entry.id === "string";
        });
        if (clean.length === 0)
            return;

        items = clean;
        const lastId = pluginService.loadPluginState(pluginId, "lastId", "");
        const lastTitle = pluginService.loadPluginState(pluginId, "lastTitle", "");
        if (lastId) {
            currentId = lastId;
            currentIndex = -1;
            for (let i = 0; i < items.length; ++i) {
                if (items[i].id === currentId) {
                    currentIndex = i;
                    break;
                }
            }
            currentTitle = currentIndex >= 0 ? items[currentIndex].title : (lastTitle || "");
        } else if (lastTitle) {
            currentTitle = lastTitle;
        }
    }

    function _saveLibraryCache() {
        if (!pluginService || !pluginId || items.length === 0)
            return;
        pluginService.savePluginState(pluginId, "wallpaperCache", items);
    }

    function _rememberSelection() {
        if (!pluginService || !pluginId)
            return;
        if (pluginService.loadPluginState(pluginId, "lastId", "") !== currentId)
            pluginService.savePluginState(pluginId, "lastId", currentId);
        if (pluginService.loadPluginState(pluginId, "lastTitle", "") !== currentTitle)
            pluginService.savePluginState(pluginId, "lastTitle", currentTitle);
    }

    function refreshLibrary(silent) {
        if (busy || refreshingLibrary)
            return;
        const quiet = silent === true;
        refreshingLibrary = true;
        if (!quiet)
            lastError = "";
        _rpc("load-wallpapers", {}, function (error, value) {
            refreshingLibrary = false;
            if (error) {
                if (quiet) {
                    console.warn("liveWallpaperControl: background library refresh failed:", error);
                    return;
                }
                actionFailed(error, I18n.trFor("liveWallpaperControl", "Failed to refresh wallpapers"));
                return;
            }

            const newItems = _buildItems(value.wallpapers || {});
            if (newItems.length === 0) {
                if (!quiet)
                    ToastService.showInfo(I18n.trFor("liveWallpaperControl", "Live Wallpaper Control"), I18n.trFor("liveWallpaperControl", "No wallpapers found"));
                Qt.callLater(root.refresh);
                return;
            }

            items = newItems;
            _saveLibraryCache();
            currentIndex = -1;
            for (let i = 0; i < items.length; ++i) {
                if (items[i].id === currentId) {
                    currentIndex = i;
                    break;
                }
            }
            currentTitle = currentIndex >= 0 ? items[currentIndex].title : "";
            _rememberSelection();
            _publishShared();
            if (!quiet)
                ToastService.showInfo(I18n.trFor("liveWallpaperControl", "Live Wallpaper Control"), I18n.trFor("liveWallpaperControl", "Wallpaper list refreshed"));
            Qt.callLater(root.refresh);
        });
    }

    function _scheduleStartupRefresh() {
        if (!pluginService || !pluginId)
            return;
        if (pluginService.getGlobalVar(pluginId, "sessionRefreshed", false))
            return;
        pluginService.setGlobalVar(pluginId, "sessionRefreshed", true);
        startupRefreshTimer.restart();
    }

    function _configWallpaperId(config, screens) {
        if (!config)
            return "";
        const entries = config.screens || [];
        const byName = ({});
        for (let i = 0; i < entries.length; ++i)
            byName[entries[i].name] = entries[i];

        const connected = screens || [];
        for (let i = 0; i < connected.length; ++i) {
            const entry = byName[connected[i]];
            if (entry && entry.wallpaper)
                return entry.wallpaper;
        }
        if ((config.cloneMode || config.spanMode) && config.globalWallpaper)
            return config.globalWallpaper;
        for (let i = 0; i < entries.length; ++i) {
            if (entries[i].wallpaper)
                return entries[i].wallpaper;
        }
        return "";
    }

    function _buildItems(libraryData) {
        const result = [];
        for (const id in libraryData) {
            const entry = libraryData[id] || {};
            const project = entry.projectData || {};
            result.push({
                id: id,
                title: project.title || id,
                type: project.type || "",
                preview: _previewUrl(entry.previewPath || "")
            });
        }
        result.sort(function (a, b) {
            const at = a.title.toLowerCase();
            const bt = b.title.toLowerCase();
            if (at < bt)
                return -1;
            if (at > bt)
                return 1;
            return a.id < b.id ? -1 : 1;
        });
        return result;
    }

    function _previewUrl(path) {
        if (!path)
            return "";
        if (path.indexOf("wallpaper://") === 0)
            return "file://" + path.substring("wallpaper://".length);
        if (path.indexOf("file://") === 0)
            return path;
        return "file://" + path;
    }

    readonly property string engineCountScript: 'n=0; for p in /proc/[0-9]*; do read -r c < "$p/comm" 2>/dev/null || continue; [ "$c" = "linux-wallpaper" ] || continue; e=$(readlink "$p/exe" 2>/dev/null) || continue; case "$e" in */linux-wallpaperengine) n=$((n+1));; esac; done; printf "%s" "$n"'

    function countEngines(callback) {
        const guard = _alive;
        Proc.runCommand(null, ["sh", "-c", engineCountScript], function (output, exitCode) {
            if (!guard.value)
                return;
            callback(exitCode === 0 ? (parseInt(output.trim(), 10) || 0) : 0);
        }, 0);
    }

    // ---------------------------------------------------------------------
    // Actions
    // ---------------------------------------------------------------------

    function toggle() {
        if (busy)
            return;
        if (!guiAvailable) {
            showMissing();
            return;
        }
        if (!guiConfig) {
            refresh(toggle);
            return;
        }

        busy = true;
        lastError = "";

        if (isEnabled) {
            _rpc("kill-all-wallpapers", {}, function (error) {
                if (error) {
                    actionFailed(error, I18n.trFor("liveWallpaperControl", "Failed to toggle wallpaper"));
                    return;
                }
                settleTimer.restart();
            });
            return;
        }

        if (!configHasWallpaper && items.length > 0) {
            writeSelection(items[0].id, true);
            return;
        }

        if (configHasWallpaper) {
            _rpc("apply-wallpapers", {}, function (error) {
                if (error) {
                    actionFailed(error, I18n.trFor("liveWallpaperControl", "Failed to toggle wallpaper"));
                    return;
                }
                settleTimer.restart();
            });
            return;
        }

        busy = false;
        lastError = I18n.trFor("liveWallpaperControl", "No wallpapers found");
        ToastService.showError(I18n.trFor("liveWallpaperControl", "Live Wallpaper Control"), lastError);
    }

    function step(delta) {
        if (busy)
            return;
        if (!guiAvailable) {
            showMissing();
            return;
        }
        if (items.length < 2)
            return;

        busy = true;
        lastError = "";
        refresh(function () {
            if (!guiAvailable || items.length < 2) {
                busy = false;
                return;
            }
            const base = currentIndex >= 0 ? currentIndex : 0;
            const next = (base + delta + items.length) % items.length;
            writeSelection(items[next].id, isEnabled);
        });
    }

    function chooseWallpaper(id) {
        if (busy || !id)
            return;
        if (!guiAvailable) {
            showMissing();
            return;
        }
        if (id === currentId && isEnabled)
            return;

        busy = true;
        lastError = "";
        refresh(function () {
            if (!guiAvailable) {
                busy = false;
                showMissing();
                return;
            }
            writeSelection(id, true);
        });
    }

    function writeSelection(id, applyNow) {
        if (!guiConfig) {
            actionFailed(I18n.trFor("liveWallpaperControl", "linux-wallpaperengine-gui is not running"), I18n.trFor("liveWallpaperControl", "Failed to switch wallpaper"));
            return;
        }

        const updated = JSON.parse(JSON.stringify(guiConfig));
        if (!updated.screens)
            updated.screens = [];

        const targets = connectedScreens.length > 0
            ? connectedScreens
            : updated.screens.map(function (screen) { return screen.name; });

        if (targets.length === 0) {
            actionFailed(I18n.trFor("liveWallpaperControl", "No connected screens"), I18n.trFor("liveWallpaperControl", "Failed to switch wallpaper"));
            return;
        }

        for (let i = 0; i < targets.length; ++i) {
            const name = targets[i];
            let entry = null;
            for (let j = 0; j < updated.screens.length; ++j) {
                if (updated.screens[j].name === name) {
                    entry = updated.screens[j];
                    break;
                }
            }
            if (entry) {
                entry.wallpaper = id;
            } else {
                updated.screens.push({
                    name: name,
                    wallpaper: id,
                    playlist: ""
                });
            }
        }

        if (updated.cloneMode || updated.spanMode)
            updated.globalWallpaper = id;

        _rpc("write-config", updated, function (error) {
            if (error) {
                actionFailed(error, I18n.trFor("liveWallpaperControl", "Failed to switch wallpaper"));
                return;
            }

            guiConfig = updated;
            configHasWallpaper = true;
            currentId = id;
            for (let i = 0; i < items.length; ++i) {
                if (items[i].id === id) {
                    currentIndex = i;
                    currentTitle = items[i].title;
                    break;
                }
            }
            _publishShared();

            if (!applyNow) {
                busy = false;
                refresh();
                return;
            }

            _rpc("apply-wallpapers", {}, function (applyError) {
                if (applyError) {
                    actionFailed(applyError, I18n.trFor("liveWallpaperControl", "Failed to switch wallpaper"));
                    return;
                }
                settleTimer.restart();
            });
        });
    }

    function actionFailed(error, title) {
        busy = false;
        lastError = title + ": " + String(error);
        ToastService.showError(title, String(error));
    }

    function showMissing() {
        const title = I18n.trFor("liveWallpaperControl", "GUI not running");
        const body = I18n.trFor("liveWallpaperControl", "Start linux-wallpaperengine-gui first");
        lastError = body;
        ToastService.showError(title, body);
    }

    Component.onDestruction: {
        _destroyed = true;
        _alive.value = false;
        _pending = ({});
        _outbox = [];
        _refreshCallbacks = [];
        connectTimer.stop();
        requestTimer.stop();
        settleTimer.stop();
        if (gui.connected)
            gui.connected = false;
    }

    // ---------------------------------------------------------------------
    // Detail page
    // ---------------------------------------------------------------------

    ccDetailContent: Component {
        Rectangle {
            id: detail

            implicitHeight: root.detailPageHeight
            radius: Theme.cornerRadius
            color: Theme.cardSurface
            border.width: 0
            clip: true

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: Theme.spacingM
                spacing: Theme.spacingS

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.spacingS

                    DIcon {
                        name: "wallpaper"
                        size: Theme.iconSize
                        color: root.isEnabled ? Theme.primary : Theme.surfaceVariantText
                        Layout.alignment: Qt.AlignVCenter
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0

                        StyledText {
                            Layout.fillWidth: true
                            text: I18n.trFor("liveWallpaperControl", "Live Wallpaper")
                            font.pixelSize: Theme.fontSizeLarge
                            font.weight: Font.Bold
                            color: Theme.surfaceText
                            elide: Text.ElideRight
                        }

                        StyledText {
                            Layout.fillWidth: true
                            text: root.statusText
                            font.pixelSize: Theme.fontSizeSmall
                            color: Theme.surfaceVariantText
                            elide: Text.ElideRight
                        }
                    }

                    DIconButton {
                        iconName: root.refreshingLibrary ? "sync" : "refresh"
                        Accessible.name: I18n.trFor("liveWallpaperControl", "Refresh wallpapers")
                        tooltipText: I18n.trFor("liveWallpaperControl", "Refresh wallpapers")
                        enabled: !root.busy && !root.refreshingLibrary
                        Layout.alignment: Qt.AlignVCenter
                        onClicked: root.refreshLibrary()
                    }
                }

                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: Theme.iconSize * 2 + Theme.spacingXL
                    radius: Theme.cornerRadius
                    color: Theme.withAlpha(Theme.surfaceContainerHigh, Theme.popupTransparency)

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: Theme.spacingM
                        anchors.rightMargin: Theme.spacingM
                        spacing: Theme.spacingM

                        DIcon {
                            name: root.isEnabled ? "play_circle" : "stop_circle"
                            size: Theme.iconSize
                            color: root.isEnabled ? Theme.primary : Theme.surfaceVariantText
                            Layout.alignment: Qt.AlignVCenter
                        }

                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: Theme.spacingXXS

                            StyledText {
                                Layout.fillWidth: true
                                text: I18n.trFor("liveWallpaperControl", "Live wallpaper")
                                font.pixelSize: Theme.fontSizeMedium
                                font.weight: Font.Medium
                                color: Theme.surfaceText
                                elide: Text.ElideRight
                            }

                            StyledText {
                                Layout.fillWidth: true
                                text: I18n.trFor("liveWallpaperControl", "Applies the selected wallpaper to every connected screen")
                                font.pixelSize: Theme.fontSizeSmall
                                color: Theme.surfaceVariantText
                                wrapMode: Text.WordWrap
                                maximumLineCount: 2
                                elide: Text.ElideRight
                            }
                        }

                        DToggle {
                            checked: root.isEnabled
                            enabled: root.guiAvailable && !root.busy
                            Layout.alignment: Qt.AlignVCenter
                            onToggled: root.toggle()
                        }
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.spacingS

                    DIconButton {
                        iconName: "chevron_left"
                        variant: "tonal"
                        Accessible.name: I18n.trFor("liveWallpaperControl", "Previous")
                        enabled: root.guiAvailable && !root.busy && root.items.length > 1
                        Layout.alignment: Qt.AlignVCenter
                        onClicked: root.step(-1)
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0

                        StyledText {
                            Layout.fillWidth: true
                            text: root.currentTitle || I18n.trFor("liveWallpaperControl", "No wallpapers found")
                            font.pixelSize: Theme.fontSizeMedium
                            font.weight: Font.Medium
                            color: Theme.surfaceText
                            elide: Text.ElideRight
                            horizontalAlignment: Text.AlignHCenter
                        }

                        StyledText {
                            Layout.fillWidth: true
                            visible: text !== ""
                            text: root.positionLabel
                            font.pixelSize: Theme.fontSizeSmall
                            color: Theme.surfaceVariantText
                            horizontalAlignment: Text.AlignHCenter
                        }
                    }

                    DIconButton {
                        iconName: "chevron_right"
                        variant: "tonal"
                        Accessible.name: I18n.trFor("liveWallpaperControl", "Next")
                        enabled: root.guiAvailable && !root.busy && root.items.length > 1
                        Layout.alignment: Qt.AlignVCenter
                        onClicked: root.step(1)
                    }
                }

                StyledText {
                    Layout.fillWidth: true
                    visible: root.lastError !== ""
                    text: root.lastError
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.error
                    wrapMode: Text.WordWrap
                    maximumLineCount: 2
                    elide: Text.ElideRight
                }

                DTextField {
                    Layout.fillWidth: true
                    placeholderText: I18n.trFor("liveWallpaperControl", "Search wallpapers")
                    leftIconName: "search"
                    text: root.searchText
                    enabled: root.guiAvailable && !root.busy && root.items.length > 0
                    onTextEdited: root.searchText = text
                }

                DListView {
                    id: pickerList
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    model: root.filteredItems
                    clip: true
                    spacing: Theme.spacingXXS
                    visible: root.filteredItems.length > 0

                    delegate: Rectangle {
                        id: row

                        required property var modelData

                        width: pickerList.width
                        height: Theme.listItemHeight
                        radius: Theme.cornerRadius
                        color: root.currentId === row.modelData.id
                            ? Theme.withAlpha(Theme.primary, 0.16)
                            : (rowMouse.containsMouse ? Theme.withAlpha(Theme.primary, 0.08) : "transparent")
                        border.width: root.currentId === row.modelData.id ? Theme.outlineWidth : 0
                        border.color: Theme.withAlpha(Theme.primary, 0.5)

                        RowLayout {
                            anchors.fill: parent
                            anchors.margins: Theme.spacingXS
                            spacing: Theme.spacingS

                            Rectangle {
                                Layout.preferredWidth: Theme.iconSize * 3 + Theme.spacingL
                                Layout.fillHeight: true
                                radius: Theme.cornerRadius
                                color: Theme.surfaceContainerHighest
                                clip: true

                                Image {
                                    id: previewImage
                                    anchors.fill: parent
                                    source: row.modelData.preview
                                    fillMode: Image.PreserveAspectCrop
                                    asynchronous: true
                                    cache: true
                                    sourceSize.width: Theme.iconSize * 8
                                    sourceSize.height: Theme.iconSize * 4
                                    visible: source !== "" && status === Image.Ready
                                }

                                DIcon {
                                    anchors.centerIn: parent
                                    name: "wallpaper"
                                    size: Theme.iconSize
                                    color: Theme.surfaceVariantText
                                    visible: !previewImage.visible
                                }
                            }

                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: Theme.spacingXXS

                                StyledText {
                                    Layout.fillWidth: true
                                    text: row.modelData.title
                                    font.pixelSize: Theme.fontSizeMedium
                                    color: Theme.surfaceText
                                    elide: Text.ElideRight
                                }

                                StyledText {
                                    Layout.fillWidth: true
                                    visible: text !== ""
                                    text: row.modelData.type
                                    font.pixelSize: Theme.fontSizeSmall
                                    color: Theme.surfaceVariantText
                                    elide: Text.ElideRight
                                }
                            }

                            DIcon {
                                name: "check_circle"
                                size: Theme.iconSize
                                color: Theme.primary
                                visible: root.currentId === row.modelData.id
                                Layout.alignment: Qt.AlignVCenter
                            }
                        }

                        MouseArea {
                            id: rowMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            enabled: !root.busy
                            onClicked: root.chooseWallpaper(row.modelData.id)
                        }
                    }
                }

                Item {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    visible: root.filteredItems.length === 0

                    StyledText {
                        anchors.centerIn: parent
                        width: parent.width - Theme.spacingL * 2
                        text: root.items.length === 0
                            ? I18n.trFor("liveWallpaperControl", "No wallpapers found")
                            : I18n.trFor("liveWallpaperControl", "No matching wallpapers")
                        font.pixelSize: Theme.fontSizeMedium
                        color: Theme.surfaceVariantText
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                    }
                }
            }
        }
    }
}
