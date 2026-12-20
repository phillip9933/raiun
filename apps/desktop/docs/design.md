# Raiun Desktop design

Raiun Desktop is the companion for people who connect an OpenCloud account, open its drive in the system file manager, manage synced folders and review transfers or recoverable edits. The Linux and Windows shells share navigation and controls. The system file manager handles ordinary file operations. Windows drive creation observations and Sync Folder history describe different sources of activity.

## Visual identity

Raiun Desktop defaults to the Storm teal appearance from Raiun 2. System typography, a labeled sidebar and compact controls follow desktop conventions. Neutral surfaces keep account and transfer state readable. The active palette identifies the current page and primary action. A separate accent stripe identifies the selected account using its saved account color. Status remains visible as text alongside icons or counts.

The [shared design reference](../../../design/raiun/DESIGN-SYSTEM.md) defines semantic surfaces, status roles and review criteria. The [desktop Storm stylesheet](../desktop-shell/src/storm.css) supplies the teal interaction roles and desktop layout. The [light](../desktop-shell/src/assets/storm-r-light.svg) and [dark](../desktop-shell/src/assets/storm-r-dark.svg) marks are unmodified copies of the approved Raiun 2 vectors. The title bar renders the mark inline and uses the color of the matching variant for the active appearance. Native icons use the dark variant's turquoise fill and a #123333 outline on the outside edge. Preserve the cutouts and render each size directly from the vector on transparency. The [native icon directory](../desktop-shell/src-tauri/icons) contains the 256 px PNG, Windows ICO at 16, 24, 32, 48, 64, 128 and 256 px, and 64 px RGBA tray icon.

## Window controls

The integrated title bar uses the active palette and light or dark surface. Its title and icon sit in the draggable region. Double-click that region to maximize or restore the window. Minimize, maximize or restore, and close are labeled buttons outside the drag area and remain reachable with Tab. The platform handles edge resizing and window shortcuts. Close follows the native close request path, which sends the window to the tray when the tray is available. The tray's Quit action shuts down the app.

## Overview and Transfers

Overview keeps Add folder and Open cloud folder near the title. The drive action follows the availability of the current account's mount. The sidebar account card shows the account name, server host and connection state. Refresh sits beside the sidebar account heading and is available from every page. Summary cards report current agent state and recent issues, and grouped rows keep folder actions near their paths.

Transfers keeps separate Activity, Saved files and Encrypted workspaces. Activity filters apply to provider history, with File Explorer drive observations shown separately on Windows. Dismissed history stays available in All. Recovery stays in Saved files or Encrypted, where the applicable file and protection controls are available. A divided list groups provider entries while retaining the status, byte counts and actions an agent reports.

Settings → Appearance offers the same named palettes and sRGB seeds as Android. Storm is the existing default. Ocean, Forest, Sunset, Orchid and Custom tint the desktop surfaces and use contrast-adjusted colors for navigation, actions and information. Custom provides separate primary, secondary and tertiary color pickers. The palette is saved across accounts and applies in Light, Dark and System appearance. Account identity and warning, error and success roles keep their own colors.

Settings → Appearance offers Default, Large and Extra large text sizes. They use webview scale factors of 100%, 112.5% and 125% so controls grow and page layouts reflow with the text. The choice is saved for the app across accounts. Account controls and navigation stay labeled at smaller window widths. Use visible keyboard focus, system theme selection and semantic status colors. Review the production frontend with isolated fixture accounts in light and dark appearance, at normal and minimum window sizes and enlarged scale. Confirm that keyboard focus reaches the navigation, overview actions and transfer controls. Native WebKitGTK and WebView2 checks are separate from browser fixture checks.
