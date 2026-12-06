# Offline OpenCloud notes

Raiun opens UTF-8 OpenCloud note files as editable Tiptap JSON. It supports the document schema used by [OpenCloud Web 8.3.0](https://github.com/opencloud-eu/web/blob/ce856ac246eaafb63fe2d7d78402168d668f3376/packages/web-pkg/src/editor/composables/strategies/tiptapJson.ts), following the format introduced in [PR 3175](https://github.com/opencloud-eu/web/pull/3175). The lockfile uses the same Tiptap 3.32.0 and ProseMirror tarball versions and SHA-512 values as that release.

The Android toolbar offers headings, emphasis, lists, checklists, quotes and undo/redo. Existing code blocks, tables, colors, alignment, links and image metadata remain in the file. The offline editor underlines link text and displays a labeled image placeholder. It has no network fetches, image uploads, link navigation or live collaboration. Clipboard input accepts plain text. Unknown or malformed content disables editing and saving. Empty files can start a blank note, and opening then saving an unchanged file returns the original text.

The page is bundled under the feature module's assets and served only inside the WebView at an app-local origin. Android disables network, file and content loads and responds only to the three exact editor asset URLs. The page's Content Security Policy disables network requests, frames and images. A per-view message channel carries initial content, edit commands and the latest document to Android. There is no JavaScript interface exposing native methods. The Android route owns persistence and account scope.

## Rebuild the bundled page

From this directory, using Node and the version of pnpm pinned in `package.json`:

```sh
pnpm install --frozen-lockfile --ignore-scripts
pnpm run build
```

This regenerates `../src/main/assets/ocnote/editor.js` and its complete bundled dependency notices. Android builds use the checked-in assets and do not invoke Node or npm. When changing the schema or bundle, check the exact upstream note fixture, unsupported-format rejection, formatted edits and metadata preservation offline.

## Opening notes from other Android apps

On Android, Raiun can handle **Open with** for a content URI whose visible path ends in `.ocnote` and whose provider reports JSON, text or generic binary data. Many providers put the filename only in document metadata. Choose **Open local note** from Raiun’s Files add menu for those files, then select the note in Android’s document picker. Raiun validates the displayed filename, read grant and UTF-8 content, and limits external notes to 256 KB.

External notes open in a separate, app-lock-protected editor with screenshot protection. The session keeps edits in memory. **Save a copy** asks Android for a new destination and leaves the source untouched. If you close with edits that have no saved copy, Raiun asks before discarding them.
