#!/bin/bash
# Remove Kickoff, its Finder Quick Actions, its cleanup schedule, its dsh plugin, and settings.
{
    BUNDLE_ID="dev.kickoff.launcher"
    PLIST="$HOME/Library/LaunchAgents/$BUNDLE_ID.cleanup.plist"

    for CANDIDATE in "/Applications/Kickoff.app" "$HOME/Applications/Kickoff.app"; do
        if [ -x "$CANDIDATE/Contents/MacOS/Kickoff" ]; then
            "$CANDIDATE/Contents/MacOS/Kickoff" --uninstall-all || true
        fi
    done

    pkill -x Kickoff 2>/dev/null || true
    launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null || true
    rm -f "$PLIST"
    rm -rf "/Applications/Kickoff.app" "$HOME/Applications/Kickoff.app"
    rm -rf "$HOME/Library/Application Support/$BUNDLE_ID/DeepSeek"
    defaults delete "$BUNDLE_ID" 2>/dev/null || true

    echo "Uninstalled."
    exit 0
}
