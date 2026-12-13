import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Common
import qs.Services
import qs.Widgets
import qs.Modules.Plugins

// Dank Ollama Usage bar widget.
// Single required setting: OLLAMA_API_KEY (sent as the Authorization header).
//
// Ollama bills cloud usage in dollars against a monthly pool of included usage
// credits, so this widget reports the balance, not a percentage of an old
// session/weekly limit:
//   curl -X POST -H "Authorization: ..." https://ollama.com/api/me
//     -> { "Plan": "pro" }
//   curl -H "Authorization: ..." https://ollama.com/api/balance
//     -> included.balance_usd / allowance_usd and period.from/until, i.e. the
//        "Refills to $60 on December 28, 2026" line on ollama.com/dashboard/usage
//        (period.until is UTC; it is rendered here in the viewer's timezone)
//   curl -H "Authorization: ..." \
//        "https://ollama.com/api/usage?range=30d&group_by=model"
//     -> daily buckets plus per-model groups, for today / 7 day / per-model detail

PluginComponent {
    id: root

    property string apiKey: pluginData.OLLAMA_API_KEY || ""
    property int updateInterval: pluginData.updateInterval || 300

    // Credit balance, as reported by /api/balance, plus the 30 day usage series
    // used for the per-model breakdown.
    property string planName: ""              // "pro", "max", "team", "" (payg)
    property real allowanceUsd: 0             // monthly credits included with the plan
    property real remainingUsd: 0             // included credits still available
    property real purchasedUsd: 0             // top-up credits still available
    property string periodFrom: ""
    property string periodUntil: ""           // UTC instant of the next refill
    property string refillLocal: ""           // the refill instant, rendered in local time
    property string timeUntilReset: ""
    property real todaySpend: 0
    property real weekSpend: 0
    property real monthSpend: 0               // rolling 30d
    property int monthRequests: 0
    property var topModels: []                // [{name, usd, reqs}] sorted by spend
    property string status: ""
    property int requestsInFlight: 0

    readonly property bool hasBalance: root.allowanceUsd > 0 && root.periodUntil !== ""
    readonly property real usedUsd: root.allowanceUsd > 0 ? Math.max(0, root.allowanceUsd - root.remainingUsd) : 0
    readonly property real spendPct: root.allowanceUsd > 0 ? root.usedUsd / root.allowanceUsd * 100 : 0
    readonly property real totalBalanceUsd: root.remainingUsd + root.purchasedUsd
    readonly property string planDisplay: root.planName === "" ? "Pay as you go" : root.planName.charAt(0).toUpperCase() + root.planName.slice(1)

    // Peak pricing for the deepseek models: 12:00-18:00 UTC, Monday-Friday.
    // Tracked live so the pill can show a $$ badge and the tooltip can render
    // the window in the user's local time.
    property bool peakPricing: false

    // Poll the usage API every updateInterval seconds.
    Timer {
        id: pollTimer
        interval: root.updateInterval * 1000
        running: root.apiKey !== ""
        repeat: true
        triggeredOnStart: true
        onTriggered: root.refresh()
    }

    // Re-evaluate peak pricing every minute so the badge flips at the exact
    // UTC boundary without waiting for the next API poll.
    Timer {
        id: peakTimer
        interval: 60000
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.peakPricing = root.isPeakPricing()
    }

    // Each poll runs three curls: the account plan, the credit balance (which
    // carries the refill date), and the 30 day usage series.
    Component {
        id: fetchMe
        Process {
            property string apiKey: ""
            command: ["curl", "-s", "-X", "POST",
                      "-H", "Authorization: " + apiKey,
                      "https://ollama.com/api/me"]
            stdout: StdioCollector {
                id: meOut
                onStreamFinished: {
                    if (meOut.text === "")
                        return
                    try {
                        var obj = JSON.parse(meOut.text)
                        if (obj.error) {
                            root.status = "api: " + obj.error
                            return
                        }
                        root.planName = (obj.Plan || "").toLowerCase()
                    } catch (e) {
                        root.status = "plan bad json"
                    }
                }
            }
            stderr: SplitParser {
                onRead: line => {
                    if (line.trim() !== "")
                        root.status = "plan error: " + line.trim()
                }
            }
            onExited: exitCode => {
                if (exitCode !== 0)
                    root.status = "plan fetch failed (exit " + exitCode + ")"
                root.requestsInFlight = Math.max(0, root.requestsInFlight - 1)
                destroy()
            }
        }
    }

    Component {
        id: fetchBalance
        Process {
            property string apiKey: ""
            command: ["curl", "-s", "-H", "Authorization: " + apiKey,
                      "https://ollama.com/api/balance"]
            stdout: StdioCollector {
                id: balanceOut
                onStreamFinished: root.applyBalance(balanceOut.text)
            }
            stderr: SplitParser {
                onRead: line => {
                    if (line.trim() !== "")
                        root.status = "balance error: " + line.trim()
                }
            }
            onExited: exitCode => {
                if (exitCode !== 0)
                    root.status = "balance fetch failed (exit " + exitCode + ")"
                root.requestsInFlight = Math.max(0, root.requestsInFlight - 1)
                destroy()
            }
        }
    }

    Component {
        id: fetchUsage
        Process {
            property string apiKey: ""
            command: ["curl", "-s", "-H", "Authorization: " + apiKey,
                      "https://ollama.com/api/usage?range=30d&group_by=model"]
            stdout: StdioCollector {
                id: usageOut
                onStreamFinished: root.applyUsage(usageOut.text)
            }
            stderr: SplitParser {
                onRead: line => {
                    if (line.trim() !== "")
                        root.status = "curl error: " + line.trim()
                }
            }
            onExited: exitCode => {
                if (exitCode !== 0)
                    root.status = "usage fetch failed (exit " + exitCode + ")"
                root.requestsInFlight = Math.max(0, root.requestsInFlight - 1)
                destroy()
            }
        }
    }

    // /api/balance carries the included monthly credits, the top-up balance and
    // the exact UTC bounds of the current credit period, which is where the
    // "refills to $60 on <date>" information comes from.
    function applyBalance(text) {
        var obj
        try {
            obj = JSON.parse(text)
        } catch (e) {
            root.status = "balance bad json"
            return
        }
        if (obj.error) {
            root.status = "api: " + obj.error
            return
        }
        var included = obj.included || {}
        var period = included.period || {}
        root.allowanceUsd = included.allowance_usd || 0
        root.remainingUsd = included.balance_usd || 0
        root.purchasedUsd = (obj.purchased || {}).balance_usd || 0
        root.periodFrom = period.from || ""
        root.periodUntil = period.until || ""
        root.refillLocal = root.formatLocalTime(root.periodUntil)
        var refillIn = root.secondsUntil(root.periodUntil)
        root.timeUntilReset = refillIn < 0 ? "" : root.formatReset(refillIn)
        root.status = ""
    }

    // Turn the 30 day series into: today, the last 7 days, and a per-model
    // breakdown. The billing period itself comes from /api/balance.
    function applyUsage(text) {
        var obj
        try {
            obj = JSON.parse(text)
        } catch (e) {
            root.status = "bad json"
            return
        }
        if (obj.error) {
            root.status = "api: " + obj.error
            return
        }
        var buckets = obj.buckets || []
        var byModel = {}
        var reqs = 0
        root.todaySpend = 0
        root.weekSpend = 0
        root.monthSpend = 0
        for (var i = 0; i < buckets.length; i++) {
            var b = buckets[i]
            if (i === buckets.length - 1)
                root.todaySpend = b.usage_usd || 0
            if (i >= buckets.length - 7)
                root.weekSpend += b.usage_usd || 0
            root.monthSpend += b.usage_usd || 0
            reqs += b.request_count || 0
            var groups = b.groups || []
            for (var j = 0; j < groups.length; j++) {
                var g = groups[j]
                var entry = byModel[g.model]
                if (!entry) {
                    entry = { name: g.model, usd: 0, reqs: 0 }
                    byModel[g.model] = entry
                }
                entry.usd += g.usage_usd || 0
                entry.reqs += g.request_count || 0
            }
        }
        var list = []
        for (var key in byModel)
            list.push(byModel[key])
        list.sort((a, b) => b.usd - a.usd)
        root.monthRequests = reqs
        root.topModels = list.slice(0, 4)
        root.status = ""
    }

    function showTooltip(text, globalPos) {
        tooltipLoader.active = true;
        if (tooltipLoader.item) {
            const currentScreen = parentScreen || Screen;
            const tooltipX = globalPos.x + 10;
            const tooltipY = globalPos.y + barThickness;
            tooltipLoader.item.show(text, tooltipX, tooltipY, currentScreen);
        }
    }

    function hideTooltip() {
        if (tooltipLoader.item) tooltipLoader.item.hide();
        tooltipLoader.active = false;
    }

    // Peak pricing applies to the deepseek models between 12:00 and 18:00 UTC,
    // Monday to Friday. Compare in UTC regardless of the machine's timezone.
    function isPeakPricing() {
        var now = new Date()
        var day = now.getUTCDay()             // 0 = Sunday, 6 = Saturday
        if (day === 0 || day === 6) return false
        var hour = now.getUTCHours()
        return hour >= 12 && hour < 18
    }

    // Render a UTC time-of-day as the equivalent local "HH:MM" string, using
    // today's date so the local timezone offset (incl. DST) is reflected.
    function utcToLocalTime(utcHour) {
        var d = new Date()
        d.setUTCHours(utcHour, 0, 0, 0)
        return Qt.formatTime(d, "HH:mm")
    }

    // Tooltip line describing the peak window in the user's local time.
    function peakPricingLine() {
        var start = root.utcToLocalTime(12)
        var end = root.utcToLocalTime(18)
        var prefix = root.peakPricing ? "Peak pricing now ($$)" : "Peak pricing"
        return prefix + ": " + start + "–" + end + " local, Mon–Fri"
    }

    function buildTooltipText() {
        var lines = [];
        lines.push(root.planDisplay);
        if (root.hasBalance) {
            lines.push("Used: $" + root.usedUsd.toFixed(2) + " of $" + root.allowanceUsd.toFixed(0)
                       + " (" + root.spendPct.toFixed(1) + "%)");
            lines.push("Remaining: $" + root.remainingUsd.toFixed(2) + " monthly"
                       + (root.purchasedUsd > 0 ? " + $" + root.purchasedUsd.toFixed(2) + " purchased" : ""));
            // The API reports the period bounds in UTC; refillLocal renders the
            // same instant in the viewer's timezone (with its abbreviation).
            lines.push("Refills to $" + root.allowanceUsd.toFixed(0) + " on " + root.refillLocal);
            if (root.timeUntilReset !== "") lines.push("Refill in " + root.timeUntilReset);
        } else {
            lines.push("Balance: $" + root.totalBalanceUsd.toFixed(2));
        }
        lines.push("Today: $" + root.todaySpend.toFixed(2) + "   Last 7d: $" + root.weekSpend.toFixed(2));
        if (root.monthRequests > 0) lines.push("30d requests: " + root.monthRequests);
        for (var i = 0; i < root.topModels.length; i++) {
            var m = root.topModels[i];
            lines.push("  " + m.name + "  $" + m.usd.toFixed(2) + " (" + m.reqs + " reqs)");
        }
        lines.push(root.peakPricingLine());
        return lines.join("\n");
    }

    Component {
        id: multiLineTooltip
        PanelWindow {
            id: tip
            WlrLayershell.namespace: "dms:tooltip"
            property string text: ""
            property real targetX: 0
            property real targetY: 0
            property var targetScreen: null

            function show(t, x, y, screen) {
                text = t;
                targetScreen = screen ?? null;
                targetX = x;
                targetY = y;
                visible = true;
            }

            function hide() { visible = false; }

            screen: targetScreen
            implicitWidth: Math.min(400, Math.max(160, textContent.implicitWidth + Theme.spacingM * 2))
            implicitHeight: textContent.implicitHeight + Theme.spacingS * 2
            color: "transparent"
            visible: false
            WlrLayershell.layer: WlrLayershell.Overlay
            WlrLayershell.exclusiveZone: -1

            anchors { top: true; left: true }

            margins {
                left: {
                    const sw = targetScreen?.width ?? Screen.width;
                    return Math.round(Math.max(Theme.spacingS, Math.min(sw - implicitWidth - Theme.spacingS, targetX)));
                }
                top: {
                    const sh = targetScreen?.height ?? Screen.height;
                    return Math.round(Math.max(Theme.spacingS, Math.min(sh - implicitHeight - Theme.spacingS, targetY)));
                }
            }

            WindowBlur {
                targetWindow: tip
                blurX: 0; blurY: 0
                blurWidth: tip.visible ? tip.width : 0
                blurHeight: tip.visible ? tip.height : 0
                blurRadius: Theme.cornerRadius
            }

            Rectangle {
                anchors.fill: parent
                color: Theme.withAlpha(Theme.surfaceContainerHigh, Theme.popupTransparency)
                radius: Theme.cornerRadius
                border.width: BlurService.borderWidth
                border.color: BlurService.borderColor

                StyledText {
                    id: textContent
                    anchors.centerIn: parent
                    text: tip.text
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceText
                    width: Math.min(implicitWidth, 400 - Theme.spacingM * 2)
                }
            }
        }
    }

    Loader {
        id: tooltipLoader
        active: false
        sourceComponent: multiLineTooltip
    }

    function refresh() {
        if (root.apiKey === "") {
            root.status = "set OLLAMA_API_KEY"
            return
        }
        // Still working on the previous poll: don't stack requests.
        if (root.requestsInFlight > 0)
            return
        root.requestsInFlight = 3
        root.todaySpend = 0
        root.weekSpend = 0
        root.monthSpend = 0
        var p = fetchMe.createObject(root, { apiKey: root.apiKey })
        p.running = true
        var b = fetchBalance.createObject(root, { apiKey: root.apiKey })
        b.running = true
        var u = fetchUsage.createObject(root, { apiKey: root.apiKey })
        u.running = true
    }

    // Render a UTC instant from the API in the viewer's local timezone, with the
    // zone abbreviation so the date is unambiguous: "28 Dec 2026 13:39 AEST".
    function formatLocalTime(iso) {
        if (iso === "")
            return ""
        var d = new Date(iso)
        if (isNaN(d.getTime()))
            return ""
        return Qt.formatDateTime(d, "d MMM yyyy HH:mm t")
    }

    // Seconds until a UTC instant from the API. Returns -1 when it is unusable.
    function secondsUntil(iso) {
        if (iso === "")
            return -1
        var d = new Date(iso)
        if (isNaN(d.getTime()))
            return -1
        return (d.getTime() - Date.now()) / 1000
    }

    function formatReset(sec) {
        var s = Math.max(0, Math.ceil(sec))
        if (isNaN(s)) return ""
        var d = Math.floor(s / 86400)
        var h = Math.floor((s % 86400) / 3600)
        var m = Math.floor((s % 3600) / 60)
        if (d >= 1) return d + "d " + h + "h " + m + "m"
        if (h >= 1) return h + "h " + m + "m"
        if (m >= 1) return m + "m"
        return "now"
    }

    // Compact countdown for the bar pill: "13d", "5h", "12m".
    function formatResetShort(sec) {
        var s = Math.max(0, Math.ceil(sec))
        if (isNaN(s)) return ""
        var d = Math.floor(s / 86400)
        if (d >= 1) return d + "d"
        var h = Math.floor((s % 86400) / 3600)
        if (h >= 1) return h + "h"
        var m = Math.floor((s % 3600) / 60)
        return m >= 1 ? m + "m" : "now"
    }

    // --- DankBar rendering -------------------------------------------------

    horizontalBarPill: Component {
        Item {
            implicitWidth: row.implicitWidth
            implicitHeight: row.implicitHeight

            Row {
                id: row
                spacing: Theme.spacingS

                Image {
                    id: icon
                    //source: "https://ollama.com/public/ollama.png"
                    source: "https://mintcdn.com/ollama-9269c548/XefrxzvUktkk84RL/images/logo-dark.png?fit=max&auto=format&n=XefrxzvUktkk84RL&q=85&s=c214b467f5623414c31d4e05c66110fb"
                    width: Theme.iconSize
                    height: Theme.iconSize
                    fillMode: Image.PreserveAspectFit
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    visible: root.apiKey !== "" && root.hasBalance
                    text: root.spendPct.toFixed(1) + "%"
                    font.pixelSize: Theme.fontSizeSmall
                    color: root.spendPct >= 90 ? Theme.error : Theme.primary
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    visible: root.apiKey !== "" && !root.hasBalance
                    text: "$" + root.totalBalanceUsd.toFixed(2)
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.primary
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    visible: root.apiKey !== "" && root.hasBalance && root.timeUntilReset !== ""
                    text: root.formatResetShort(root.secondsUntil(root.periodUntil))
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceVariantText
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    visible: root.apiKey === ""
                    text: "set OLLAMA_API_KEY"
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceVariantText
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    visible: root.peakPricing
                    text: "$$"
                    font.pixelSize: Theme.fontSizeSmall
                    font.bold: true
                    color: Theme.error
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledText {
                    visible: root.status !== "" && root.apiKey !== ""
                    text: "⚠"
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.error
                    anchors.verticalCenter: parent.verticalCenter
                }
            }

            MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: Qt.NoButton
                onEntered: {
                    const globalPos = mapToItem(null, width / 2, height / 2);
                    root.showTooltip(root.buildTooltipText(), globalPos);
                }
                onExited: root.hideTooltip()
            }
        }
    }

    verticalBarPill: Component {
        Item {
            implicitWidth: col.implicitWidth
            implicitHeight: col.implicitHeight

            Column {
                id: col
                spacing: Theme.spacingXS

                Image {
                    id: vicon
                    //source: "https://ollama.com/public/ollama.png"
                    source: "https://mintcdn.com/ollama-9269c548/XefrxzvUktkk84RL/images/logo-dark.png?fit=max&auto=format&n=XefrxzvUktkk84RL&q=85&s=c214b467f5623414c31d4e05c66110fb"
                    width: Theme.iconSize
                    height: Theme.iconSize
                    fillMode: Image.PreserveAspectFit
                    anchors.horizontalCenter: parent.horizontalCenter
                }

                StyledText {
                    visible: root.apiKey !== "" && root.hasBalance
                    text: root.spendPct.toFixed(0) + "%"
                    font.pixelSize: Theme.fontSizeSmall
                    color: root.spendPct >= 90 ? Theme.error : Theme.primary
                    anchors.horizontalCenter: parent.horizontalCenter
                }

                StyledText {
                    visible: root.apiKey !== "" && !root.hasBalance
                    text: "$" + root.totalBalanceUsd.toFixed(2)
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.primary
                    anchors.horizontalCenter: parent.horizontalCenter
                }

                StyledText {
                    visible: root.apiKey !== "" && root.hasBalance && root.timeUntilReset !== ""
                    text: root.formatResetShort(root.secondsUntil(root.periodUntil))
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceVariantText
                    anchors.horizontalCenter: parent.horizontalCenter
                }

                StyledText {
                    visible: root.peakPricing
                    text: "$$"
                    font.pixelSize: Theme.fontSizeSmall
                    font.bold: true
                    color: Theme.error
                    anchors.horizontalCenter: parent.horizontalCenter
                }

                StyledText {
                    visible: root.apiKey === ""
                    text: "set API key"
                    font.pixelSize: Theme.fontSizeSmall
                    color: Theme.surfaceVariantText
                    anchors.horizontalCenter: parent.horizontalCenter
                }
            }

            MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: Qt.NoButton
                onEntered: {
                    const globalPos = mapToItem(null, width / 2, height / 2);
                    root.showTooltip(root.buildTooltipText(), globalPos);
                }
                onExited: root.hideTooltip()
            }
        }
    }
}
