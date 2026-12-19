# Changelog

Version sections supply the website changelog, cumulative updater notes and individual GitHub release notes.

## 0.3.0

The RAW release.

- Stacking shows photos with the same name in the same folder as one item, such as a RAW file and its JPEG. Set it up in Settings ▸ Viewing ▸ Timeline.
- **Stack** chooses RAW files with other images, or all photos. **Match by** can also require the same capture time, and **Show** prefers the processed image or the RAW.
- Once stacking is set up, a toolbar button and View ▸ Stack Photos turn it on or off. The selection is kept, and the selected photo stays in place on screen.
- Stacked items show a badge with their file count. The Info panel lists the other files and includes them in the selection's size and file count.
- Favorites, ratings, tags, rotation, album changes, deletion, downloads, drags, copy and Edit With apply to every file of a selected stack. Rotation turns each file to match the shown one.
- A stack with only some favorite files shows a striped heart. Toggling the favorite then favorites every file.
- The toolbar heart follows the selection without a delay, also in large libraries. It is striped when only some of the selected files are favorites.
- When a stack holds more than one file type, **Download**, **Download To** and **Edit With** offer All Files or one file type. Downloading from the viewer includes the stack's other files.
- Sony ARW originals open and download, instead of failing with "The NAS returned an unexpected response".
- Browse Folders, Group by Day and Stack Photos form their own group in the toolbar, and their icons show the current state.
- The filter button shows a filter as applied only when criteria are set.
- Edit With, downloads and other selection actions work in a filtered view while the timeline is still loading.
- Filtering uses less CPU.
- Loading the library in the background no longer stops partway when stacking or a filter is on, or when the metadata cache is cleared.
- When the album or folder you are viewing fails to load, the rest of the library keeps loading in the background.
- Photos you scroll to load ahead of background loading, also when they were already queued.
- A video that was replaced on the NAS by one of another length plays again after you reopen it.
- Switching accounts frees the memory of the previous account's library and filter.
- Signing in again to a saved account opens its library directly. Going back from setup no longer deletes that account's offline cache and saved sign-in.
- Going back, cancelling or closing Add Account during a sign-in no longer opens the account afterwards.
- Add Account stays open and shows the error when the sign-in cannot be saved, and no longer starts with the details of another account.
- The Download Thumbnails step after sign-in shows when a library cannot be read, and can continue without Shared Space.
- Account names include the port, so accounts on the same server with different ports can be told apart.
- Each account restores its own album, folder and scroll position. The saved position is reset once after this update.
- The viewer stays on the same photo when new or deleted photos move it to another part of a large day.
- In Recently Added, closing the viewer or revealing a photo from Activity scrolls to the photo.
- Map pins no longer reappear after the last located photo is gone.
- The map opens at the right zoom when photos lie on both sides of the date line.
- Edit With opens the photo under the pointer while the timeline is changing, instead of failing with "The photo could not be verified".
- Selection actions no longer stay refused after a background read changed the timeline, clearing the metadata cache failed, or Favorites could not be updated after a favorite change.
- Refresh no longer keeps an outdated timeline, album list, or People, Subjects, Tags or Places list whose loading had started before it.
- Refresh shows changes in albums that were already opened since the app started.
- Retrying a download or Edit With works after the filter or stacked view was closed.
- Uploads interrupted before they finish are no longer reported as uploaded.
- Cancelling an unrelated read no longer cancels the sign-in a download or upload is waiting for.
- Rating, tagging or rotating a photo now updates its copies in other albums.
- Removing photos from an album reports a problem if the NAS still lists them.
- A deletion that only partly succeeds lists just the photos still on the NAS, and History records how many were deleted.
- A deletion whose result could not be read is reported as unconfirmed instead of failed.
- Albums no longer keep showing a deleted photo as current when the deletion could not be checked.
- The map drops deleted photos even when checking a large deletion was interrupted.
- Adding a stack to an album in Shared with me adds every file of the stack.
- While you hold Command, the check on a sidebar album appears for a stack only when the album holds all of its files.
- The expiry of a shared album ends on the chosen day in time zones where a clock change skips midnight.
- Albums shows the error and Try Again when one of its lists cannot be read, instead of loading forever.
- A sharing change refused because the settings had changed is reported as failed, with nothing saved, instead of uncertain.
- An album's header shows its date range when the album contains photos from before 1970.
- Adding a new tag to an outdated selection no longer leaves an unused tag.
- Refresh updates the open People, Subjects, Tags or Places list, folder covers taken from subfolders, and place names in the Info panel.
- Opening the Info panel in the viewer lists the other files of a stack right away.
- A closed Info panel no longer requests place names.
- Thumbnail downloads that fail fully or partly show in Activity with Retry, instead of finishing as done.
- Changing the thumbnail quality during a thumbnail download continues it at the new quality.
- A thumbnail download no longer pauses for a full cache when nothing is left to download, and it downloads incomplete thumbnail files again.
- When the cache is full, thumbnails at the current quality are kept over other sizes, also in the caches of other accounts.
- Changing a favorite or rating in one space no longer removes the failed change of a different photo in the other space from Activity.
- A long-running transfer that fails after many newer ones stays in Activity with its Retry button.
- Copy Details in History lists the items that failed, with their error messages.
- The file size filter compares minimum and maximum correctly when their units differ, and rejects sizes that are too large instead of crashing.
- Cancelling a drag to Finder stops the remaining files. Files already copied stay.
- A dragged file that cannot be saved after the download finished appears in Activity.
- Dragging photos whose names macOS treats as the same, such as Straße.jpg and Strasse.jpg, delivers them in one folder instead of failing.
- The browser no longer jumps or shifts when photo details load, and it no longer saves a position under the wrong day.
- When you return to the app after a long break, it signs in to the NAS again right away if the session expired, so photos you open don't have to wait for it.
- The viewer says "Signing in to the NAS" while a photo or video waits for the sign-in.
- When you swipe down to close a Live Photo, the badge stays round, shrinks with the photo and fades out smoothly.
- Holding the mouse button while the viewer changes photos no longer drags out or plays the next photo.
- Cancelling a swipe to close the viewer no longer leaves the Live Photo badge loading.
- A Live Photo returns to the still when its playback fails partway.
- Changing photos with the keyboard during a swipe no longer makes the next swipe jump.
- When a rotation fails after you moved to another photo, the viewer keeps showing that photo instead of the previous one.
- Rotating, rating or tagging a photo in a Favorites viewer works after favorites changed, instead of failing with "The collection changed".
- Rotating or fixing thumbnails is refused when the collection changed since the photos were selected, as for normal rotation.
- A favorite change that is refused no longer stops Favorites from updating after an earlier change.
- Changing a favorite no longer marks outdated photo details as current.
- A photo you favorite again right after removing it returns to Favorites at once.
- The viewer shows favorites changed on another device, also for photos you favorited in the same viewer.
- The viewer's favorite button no longer shows an old error after a retry from Activity succeeded.
- Scrolling in a stacked or filtered view loads nearby days first, also while the rest of the library is still queued.
- When parts of a library could not be loaded for a filter, an empty result and the Filter popover offer Try Again.
- A stacked view no longer says the library is empty while its first photos are still loading or the NAS is unreachable.
- Filtering pauses while the timeline is being checked again and then continues by itself.
- Scrolling after changing a filter loads more results again without a new scroll gesture.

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
