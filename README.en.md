English · [Русский](README.md)

# Happ Monitor 4.2

A macOS menu bar companion for [Happ](https://www.happ.su/). The center stroke of the HM icon turns green when a request through the tunnel succeeds. Open the menu to see latency, switch servers or repair a connection.

[Download Happ Monitor 4.2 for Apple silicon](https://github.com/DenisZhutaev/happ-monitor/releases/download/v4.2.0/Happ-Monitor-4.2-arm64.dmg) · macOS 13+

Open the disk image and drag Happ Monitor into Applications. This build uses a local signing certificate and is not notarized by Apple. macOS may block it. You can also build from source below. Intel Macs require a source build.

## Appearance in 4.2

Open **HM → Country and server settings… → General** and choose **System**, **Light** or **Dark** under **Appearance**. The change takes effect immediately and survives a restart. System follows the Mac’s appearance. Light and Dark affect only Happ Monitor.

![Switching between System, Light and Dark in Happ Monitor 4.2](docs/assets/settings-demo-v4-2.gif)

On macOS 27, Happ Monitor explicitly requests visible icons for its main menu commands. All commands keep their text labels. The theme selector is available in all six interface languages.

### Navigation and modes

- Settings use a sidebar in wide windows and tabs in compact windows. The current section stays selected when you resize.
- Change modes in General or in the HM menu. On a healthy connection the target intervals are 12 seconds for speed, 20 for stability and 36 for energy saving.
- Use the help button next to the mode selector for indicator colors and server selection rules.

## Everyday use

- Pick a mode for speed, stability or lower energy use. On battery power, the monitor can reduce checks at 20% charge or below.
- Open Favorites to switch servers. Automatic switching pauses for two minutes after a manual selection. Recovery prioritizes allowed servers with a known country, then falls back to other eligible entries.
- Choose Repair Connection to check the current route first. If it works, the monitor keeps the current server. If the Mac loses its network link, recovery waits for the link to return.
- Compare checks over an hour, day or week. Request success and confirmed connected time are separate metrics. A gap longer than 45 seconds does not count as confirmed time.
- Use the diagnostics submenu to run setup, save a report, transfer settings or check for updates. Optional shortcuts use Control + Option + Command with H for the menu, R for repair and S for statistics.

The interface supports English, Russian, Simplified Chinese, Spanish, French and Arabic.

## Build and run

Use macOS 13 or later with Xcode Command Line Tools, OpenSSL 3 and Happ installed at /Applications/Happ.app. Connect once in Happ. From the project directory, run the signing setup only if you do not already have a signing identity.

```sh
zsh setup-signing.sh
zsh build.sh
zsh install.sh
open "$HOME/Applications/Happ Monitor.app"
```

The setup script adds a local certificate to your login keychain for code signing. Reuse it for future builds. Set HAPP_SIGNING_IDENTITY to select another identity. Local signing does not include Apple notarization.

Allow Accessibility control for server selection. Background checks work without an open Happ window. Reading subscriptions, measuring server latency and switching servers may require Happ to be visible on the current desktop.

## Data and updates

Checks request HTTP 204 from www.gstatic.com and, if needed, cp.cloudflare.com. The app keeps settings, recent servers and statistics on your Mac. Diagnostic logs expire after 24 hours. Review exported settings before sharing them because rules can include server and subscription names.

Daily GitHub Releases checks can be disabled. Installation requires confirmation, a compatible disk image and a signature matching the installed app. For a personal signing identity, rebuild from source with the same certificate.

## Verify and package

```sh
app=".build/Happ Monitor.app/Contents/MacOS/HappMonitor"
"$app" --self-test
"$app" --menu-self-test
"$app" --ui-self-test
zsh package.sh
```

Run menu and window checks in a graphical macOS session. The package script verifies the signed app and writes a disk image to the dist directory.
