import QtQuick
import qs.Common
import qs.Modules.Plugins
import qs.Widgets

PluginSettings {
    id: root
    pluginId: "dankOllamaUsage"

    StyledText {
        width: parent.width
        text: "Dank Ollama Usage"
        font.pixelSize: Theme.fontSizeLarge
        font.weight: Font.Bold
        color: Theme.surfaceText
    }

    StyledText {
        width: parent.width
        text: "Shows monthly usage credits used against your plan's included amount."
        font.pixelSize: Theme.fontSizeSmall
        color: Theme.surfaceVariantText
        wrapMode: Text.WordWrap
    }

    StringSetting {
        settingKey: "OLLAMA_API_KEY"
        label: "OLLAMA_API_KEY"
        description: "Authorization header value sent to https://ollama.com/api/me and /api/usage"
        placeholder: "sk-..."
        defaultValue: ""
    }

    SliderSetting {
        settingKey: "updateInterval"
        label: "Update interval (seconds)"
        description: "How often the usage API is polled"
        defaultValue: 300
        minimum: 30
        maximum: 3600
        unit: "sec"
    }

    SliderSetting {
        settingKey: "monthlyResetDay"
        label: "Monthly reset day (optional)"
        description: "Day of month your included usage resets (see ollama.com > Settings > Billing, it matches your subscription start day). 0 = report a rolling 30 days instead."
        defaultValue: 0
        minimum: 0
        maximum: 31
        unit: "day"
    }

    SliderSetting {
        settingKey: "monthlyCreditUsd"
        label: "Included credits override (USD, optional)"
        description: "Defaults to the plan's published credits: Pro $60, Max $300, Team $1000. Set this if your plan differs."
        defaultValue: 0
        minimum: 0
        maximum: 1000
        unit: "USD"
    }
}
