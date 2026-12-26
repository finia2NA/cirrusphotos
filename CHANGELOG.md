# Changelog

Version sections supply the website changelog, cumulative updater notes and individual GitHub release notes.

## 0.3.1a

- In a narrow window, the system overflow menu no longer appears next to the More menu with Info and Activity inside it.
- Showing or hiding the sidebar no longer leaves toolbar controls in the wrong menu.

## 0.3.1

- In a narrow window, toolbar controls move to a More menu at the end of the toolbar instead of the system overflow menu. The controls on the right stay at the window's edge, and each group keeps its order.
- The least important controls leave first, and Back and Activity always stay. In the viewer, the inspection tools go first, then the other controls, Info and the title. In the timeline, rotation and favorites go first, the thumbnail size becomes two buttons, and Info stays longest.
- The photo title in the viewer toolbar stays centered when there is room, and moves aside before any control is hidden.
- The timeline's first row no longer touches the toolbar, so its selection outline shows.

## 0.3.0

The RAW release. Stacking shows a RAW file and its JPEG as one photo, and many bugs across the app are fixed.

Stacking:

- Photos with the same name in the same folder show as one item. Set it up in Settings ▸ Viewing ▸ Timeline: stack RAW files with other images or all photos, optionally require the same capture time, and choose whether the processed image or the RAW is shown.
- A toolbar button and View ▸ Stack Photos turn stacking on or off. The selection is kept, and the selected photo stays in place on screen.
- Stacked items show a badge with their file count, and the Info panel lists the other files.
- Favorites, ratings, tags, rotation, album changes, deletion, downloads, drags, copy and Edit With apply to every file of a stack. Rotation turns each file to match the shown one.
- When a stack holds more than one file type, Download, Download To and Edit With offer All Files or one file type.
- The heart is striped when only some files of a stack or selection are favorites. Toggling it then favorites all of them.

Improvements:

- Sony ARW originals open and download, instead of failing with "The NAS returned an unexpected response".
- When you return to the app after a long break, it signs in to the NAS again right away if the session expired, so photos you open don't have to wait for it.
- Days you scroll to load ahead of background loading, also in filtered views.
- After launch, background loading no longer reads through days that have not changed, so thumbnails appear sooner while it runs.
- Filtering uses less CPU. Edit With, downloads and other actions work in a filtered view while the timeline is still loading, and Try Again loads the parts of a library that a filter could not read.
- Browse Folders, Group by Day and Stack Photos form their own group in the toolbar, and their icons show the current state.
- Thumbnail downloads that fail show in Activity with Retry, and changing the thumbnail quality continues a running download at the new quality.

Fixes in the library and albums:

- Background loading no longer stops partway when a filter is on, the metadata cache is cleared, or the shown album or folder fails to load.
- Refresh (⌘R) also updates albums you already opened, open People, Subjects, Tags and Places lists, and folder covers, and no longer keeps lists whose loading had started before it.
- Edit With and other actions no longer fail with "The photo could not be verified" while the timeline is changing, or stay refused afterwards.
- Refresh no longer fails with "A newer metadata value replaced this request" when photos load or change meanwhile.
- Edit ▸ Delete no longer stays disabled for a selected photo after a stacked view changes or VoiceOver selects it.
- Filter Photos opens from the toolbar's overflow menu in a narrow window.
- Folders that contain only subfolders no longer say "No photos" while stacking is on.
- People, Subjects, Places and Map say that your account has no permission for them in Shared Space, instead of showing an error number.
- The browser no longer jumps when photo details load.
- Rating, rotating, deleting and album commands no longer stay disabled after the timeline changes in a filtered view.
- Rating, tagging or rotating a photo updates its copies in other albums.
- Deletions that only partly succeed or could not be checked are reported as such, and albums and the map no longer keep showing deleted photos.
- Albums shows an error and Try Again when a list cannot be read, instead of loading forever.
- The map opens at the right zoom when photos lie on both sides of the date line.
- The file size filter compares minimum and maximum correctly when their units differ, and rejects sizes that are too large instead of crashing.

Fixes in the viewer and Favorites:

- The viewer stays on the same photo when new or deleted photos move it to another part of a large day.
- Rating keys work while an earlier rating or tag change is still being sent, instead of only playing the alert sound. Each rating goes to the photo you pressed the key on, also right after you move to the next photo. The same applies to favorites, tags, rotation and adding to a sidebar album.
- The viewer no longer stays stuck loading the next photo, such as after the connection returns or an original is retried.
- The viewer no longer says that a photo is not cached while the app is still signing in.
- Holding the mouse button or swiping while the viewer changes photos no longer affects the next photo.
- Live Photos return to the still when playback fails, and cancelling a swipe to close no longer leaves their badge loading.
- A rotation that fails after you moved on no longer brings back the previous photo.
- Rotating, rating or tagging works in a viewer whose view has changed, instead of failing with "The collection changed". This includes rating one photo after another in an Unrated view, stacked views that are still loading, and Favorites.
- The viewer follows a stacked or filtered view when the library changes, instead of failing until you reopen it.
- Favorites keeps updating after a refused change, shows a photo you favorite again at once, and the viewer shows favorites changed on another device.
- A video that was replaced on the NAS plays again after you reopen it.

Fixes in accounts, transfers and storage:

- Going back from account setup no longer deletes a saved account's offline cache and sign-in. Signing in again to a saved account opens its library directly.
- Each account restores its own album, folder and scroll position. The saved position is reset once after this update.
- Switching accounts frees the memory of the previous account's library.
- Uploads interrupted before they finish are no longer reported as uploaded.
- Cancelling a drag to Finder stops the remaining files, and a dragged file that cannot be saved appears in Activity.
- Failed transfers and changes stay in Activity with their Retry button, and Copy Details in History lists the items that failed.
- When the cache is full, thumbnails at the current quality are kept over other sizes.

Fixes #143, #144, #146 to #160 and #163, along with many smaller problems found while reviewing the app.

The first launch after this update re-reads library metadata from the NAS. Downloaded photos and videos are kept. A connection to the NAS is needed to reload the library metadata.

## 0.2.4

- Camera RAW files show a RAW badge in the library and the filmstrip. They no longer sit on a grey background, and their selection outline fits the photo.
- Portrait RAW files are rotated correctly in the viewer.
- Settings ▸ Viewing has a separate **RAW quality**, defaulting to Large, so RAW originals are only downloaded when you choose to.
- A filter applies to the timeline as shown and updates when the library changes, instead of failing with "The source collection changed before this filter was registered."
- The Info panel no longer shows "Info unavailable" for photos in a filtered view while the filter is still updating.

## 0.2.3a

- Minor fixes in the Storage and About sections of Settings.

## 0.2.3

- File ▸ **Upload to …** uploads photos and videos to the shown library, folder or album, as dropping them there does.
- Uploads from a new account work right away. Before, the NAS refused them with "Synology API error 117" until Synology Photos had been opened on the web.
- When an account has no access to Shared Space, Shared Space says so and suggests asking the NAS administrator, instead of showing errors.
- The "Download Thumbnails?" sign-in step and **Download Thumbnails…** no longer wait forever when the NAS refuses Shared Space. They offer Personal Space only.
- The background sync finishes instead of retrying Shared Space collections that the account may not open.

Fixes #139 and #140.

## 0.2.2

- Settings ▸ General shows whether macOS allows local network access. When the NAS can't be reached at sign-in, the app says why instead of reporting that the Internet connection is offline.
- Photos stay on screen while the library updates after an upload, a deletion or another change.
- Fewer changes on the NAS make the app reload the whole library, and checking the library takes much less CPU.
- In the viewer you can swipe to a photo before its preview has loaded.

Fixes #141.

## 0.2.1

- The background sync pauses while the NAS can't be reached and continues where it left off once the NAS answers. Activity shows it as paused meanwhile.
- When the saved sign-in can't be used, because Keychain access was denied or the NAS rejected it, a screen says so and offers Try Again or Sign In Again.
- Toolbar buttons show their own help text, and it stays open while a sync runs.
- Clicking the selected sidebar item again returns to its top level, such as the album list or the top folder.
- The Highlight Peaking button shows its filled symbol while peaking is on, like the other viewer tools.

Fixes #134, #135, #136 and #137.

## 0.2.0

- Places lists the places of located photos in Personal and Shared Space, with a cover and photo count; opening one shows its photos. The Info panel shows a photo's place, and clicking it opens that place.
- Favorites, ratings, tags, album removals and deletions show in the browser and viewer as soon as the NAS accepts them. If reading the photos back fails, their previous state returns.
- After a favorite change, upload, album change or deletion, only the affected collections are read again from the NAS, not the whole library, so changes finish sooner. Refresh (⌘R) still checks everything.
- Pinned albums show their check as soon as the NAS confirms an addition.
- Digit keys 1–5 set a rating, and 0 clears it; choosing a rating every selected photo already has clears it too. Thumbnails and the filmstrip show a rating badge beside the favorite heart. On narrow thumbnails the two badges combine, and an ellipsis shows when they don't fit.
- The viewer stays on the open photo when the library reloads, such as after clearing the metadata cache. If the photo is gone, it moves to the nearest one.
- The timeline fills the window after entering full screen.
- Toolbar items no longer jump when a photo opens or closes.
- The loading progress of an original no longer jumps back.
- Collection cards and person suggestions say "1 item" instead of "1 items".

Fixes #93, #122, #123, #125 and #131.

The first launch after this update automatically rebuilds cached library metadata from the NAS. Cached photo and video files are retained. A connection to the NAS is needed to reload the library metadata.

## 0.1.11a

- Photos opened in the viewer no longer stay at their preview, and videos play again, after the library metadata was cleared or rebuilt while the app was running.

## 0.1.11

- Drag pinned albums in the sidebar to reorder them; the drop lands above or below the row you're over. With no pins, drop an album on the placeholder row to pin it.
- Photo ▸ Add to Sidebar Album (⌘1–⌘9) adds the viewer photo or the selection to one of the first nine pinned albums. Holding Command shows each pin's number, or a check when the album already holds the selection.
- Pinned albums show a spinner while photos are being added to them, then a check or a red cross.
- The filmstrip, histogram, highlight peaking and focus edges stay on or off across launches. Hiding their toolbar buttons turns them all off.
- The viewer lists all of a photo's problems together, such as an empty file on the NAS, previews the NAS couldn't create, or an original that failed to load or can't be decoded. Videos show the NAS problems too.
- Thumbnails and originals keep loading after the NAS session expires while the app sits idle. Videos, downloads, uploads and profile photos also recover from an expired session.
- Photos that failed to load while the NAS was unreachable reload once it answers again.
- WebP thumbnails load.
- When the NAS couldn't make a thumbnail at the chosen size (as with some HEVC videos), the nearest smaller size shows, or else a larger one.

Fixes #114, #127, #128, #129 and #130.

## 0.1.10

- The Group by Day toggle in the toolbar is available in albums, filtered Map results and every other photo collection, not only the main timeline.

## 0.1.9a

- Folder cards use Synology’s single-image, composite and custom covers in Personal and Shared Space. Folders without a supplied cover keep Cirrus’s derived thumbnails.
- Refresh from NAS picks up changed folder covers while cached covers remain available offline.
- Custom folder covers no longer produce unreadable-details warnings. Genuine warnings identify the affected detail.
- Failed entries in Activity and History have a Copy Details icon, also available in the right-click menu.

Fixes #120 and #121, following the original folder report in #116. Thanks to @timvdsm for reporting the problems, testing the fixes and providing detailed follow-up.

The first launch after this update automatically rebuilds cached library metadata from the NAS. Cached photo and video files are retained. A connection to the NAS is needed to reload the library metadata.

## 0.1.9

- Folder cards use Synology’s single-image, composite and custom covers in Personal and Shared Space. Folders without a supplied cover keep Cirrus’s derived thumbnails.
- Refresh from NAS picks up changed folder covers while cached covers remain available offline.
- Custom folder covers no longer produce unreadable-details warnings. Genuine warnings identify the affected detail.
- Failed entries in Activity and History have a Copy Details icon, also available in the right-click menu.

Fixes #120 and #121, following the original folder report in #116. Thanks to @timvdsm for reporting the problems, testing the fixes and providing detailed follow-up.

The first launch after this update automatically rebuilds cached library metadata from the NAS. Cached photo and video files are retained. A connection to the NAS is needed to reload the library metadata.

## 0.1.8a

- Shared Space folders are listed even when the NAS reports a folder's cover or permissions in an unexpected form; such folders are noted in History.
- A folder loading error is no longer hidden under the toolbar.

## 0.1.8

- Live Photo motion and videos play in albums shared with you.
- Videos in your own albums play again.
- Photo quality in Settings chooses what the viewer loads: Large, Large then Original, or Original.
- Thumbnail, photo and video quality are together under Settings ▸ Viewing ▸ Quality, and several viewing settings explain their options with a help button.
- When a video can't play, the viewer says why.
- The viewer says Original instead of Full.

## 0.1.7a

- Photos in Shared Space folders load for accounts that are allowed only some Shared Space folders.
- When the original of a photo isn't available, such as in a folder or shared album you may only view, the viewer shows the large preview and says it's the highest resolution you're permitted, with the reason on hover.

## 0.1.7

- Photos in Shared Space folders load for accounts that are allowed only some Shared Space folders.
- When the original of a photo isn't available, such as in a folder or shared album you may only view, the viewer shows the large preview and says it's the highest resolution you're permitted, with the reason on hover.

## 0.1.6a

- Shared Space folder view works for accounts that are allowed only some Shared Space folders.
- For such accounts, the Shared Space library offers to browse folders instead of showing an error.
- Add to Favorites or Remove from Favorites is available in the right-click menu of photos in the grid and viewer.

## 0.1.6

- Shared Space folder view works for accounts that are allowed only some Shared Space folders.
- For such accounts, the Shared Space library offers to browse folders instead of showing an error.
- Favorite or Unfavorite is available in the right-click menu of photos in the grid and viewer.

## 0.1.5

- The library window opens on first launch even while the automatic update question is shown.
- With automatic update checks on, the app checks for updates at every launch.

## 0.1.4

- Scrolling the photo grid and dragging the timeline scrubber are smoother.

## 0.1.3

- Settings shows storage as one bar against a cache maximum shared by all accounts; the least recently opened accounts are trimmed when it is exceeded.
- Thumbnail downloads pause near the cache maximum, and a larger size can be chosen.
- Clearing the cache in Settings removes only images.
- Focus rings appear only after pressing Tab.
- The thumbnail quality and cache size setup page is skipped once it has been completed.

## 0.1.2

- Dragging several photos shows a single count badge.
- A photo open in the viewer can be dragged onto an album.
- View ▸ Group by Day, also a toolbar button, shows photos in one continuous grid without day headings.
- Viewer tool buttons show on and off with filled symbols instead of a blue tint.

## 0.1.1

- Setup pages have Back buttons.
- The thumbnail setting is labeled "Thumbnail quality".
- The sign-in progress spinner sits next to the Sign In button.

## 0.1

First public alpha.

- Browse Personal Space and Shared Space as a day-grouped timeline, with a photo and video viewer.
- Browse Favorites, Recently Added, People, Subjects, Tags, folders, albums and a map.
- Filter cached photos by filename, camera, tags, rating and other criteria, also offline.
- Create and share albums; favorite, rate, tag, rotate, delete, download and upload photos.
- Thumbnails, metadata and originals are cached on disk with a size limit you set.
- Updates arrive through the built-in updater.
