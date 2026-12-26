#!/bin/bash
# Remove Kickoff, its Finder Quick Actions, its cleanup schedule and its dsh plugin.
BUNDLE_ID="dev.kickoff.launcher"
APP="$HOME/Applications/Kickoff.app"
PLIST="$HOME/Library/LaunchAgents/$BUNDLE_ID.cleanup.plist"
DSH_DESKTOP_PROFILE="${DSH_HOME:-$HOME/.dsh}/profiles/desktop"
DSH_DESKTOP_CLI="/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"
if [ ! -x "$DSH_DESKTOP_CLI" ]; then
    DSH_DESKTOP_CLI="$HOME/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"
fi

if [ -x "$DSH_DESKTOP_CLI" ] && [ "$DSH_DESKTOP_PROFILE/node_modules/dsh-kickoff" -ef "$APP/Contents/Resources/dsh-kickoff" ]; then
    "$DSH_DESKTOP_CLI" plugin --profile desktop remove --offline dsh-kickoff || exit 1
fi

if [ -f "$APP/Contents/Resources/FinderQuickAction.wflow" ]; then
    "$APP/Contents/MacOS/Kickoff" --uninstall-finder-actions || exit 1
fi

pkill -x Kickoff 2>/dev/null
launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null
rm -f "$PLIST"
rm -rf "$APP"
rm -rf "$HOME/Library/Application Support/$BUNDLE_ID/DeepSeek"
defaults delete "$BUNDLE_ID" 2>/dev/null

echo "Uninstalled."
