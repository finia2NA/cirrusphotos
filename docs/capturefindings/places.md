# Places (2026-11-25)

Evidence: `docs/captures/placescollection.har` and `docs/captures/placescollectionsharedspace.har` (Synology Photos web client: open Places, then two places, in Personal and Shared Space), item responses with `geocoding_id` in earlier web captures, and a read-only probe on the disposable `phototest` account. No place names or IDs from the main account are recorded here beyond the fixture shapes.

## Capture

- The Places view sends `Browse.Geocoding count` v1, then `list` v1 with `offset`, `limit=100` and `additional=["thumbnail"]`. Rows carry `id`, `name`, `first_level`, `second_level`, `country`, `country_id`, `item_count` and a photo thumbnail, ordered by `item_count`, highest first.
- `name` is `second_level, first_level`, or `first_level` alone. The levels are not fixed address fields: a level can be a city, county or district. There are no aggregate country or region entries.
- Names are not unique: two entries with the same name, levels and item addresses held disjoint photos. An item's place therefore cannot be derived from its `address`.
- Opening a place sends `Browse.Timeline get` v6 with `geocoding_id`, then `Browse.Geocoding get` v1 (`id=[…]`), then `Browse.Item list` v7 with `geocoding_id` and each section's day window. The day counts add up to the place's `item_count`.
- Shared Space uses the same calls under `SYNO.FotoTeam` with its own catalog and IDs.
- Item `get` and Diff v7 return `additional.geocoding_id` as a single integer when requested; located items belong to exactly one place.

## Probe on `phototest`

- `Browse.Item list` v7 with `geocoding_id` returned only that place's items, with or without a day window (3 of the 21 items in the same unfiltered window).
- `Browse.Geocoding list` with `limit=500` returned the whole 25-entry catalog in one page.
- `SYNO.FotoTeam.Browse.Geocoding list` returned 801 for the folder-only Shared Space account.

## Diff coverage (2026-11-25, `phototest`)

Three runs each uploaded one owned geotagged JPEG (unique pixels, GPS far from the account's other photos), followed Diff v7 `list` (`additional` with `gps` and `geocoding_id`), `Browse.Item get`, `Browse.Geocoding list` and `SYNO.Foto.Index get`, then deleted the fixture. A state counted as settled after 90 seconds with empty index queues. All three runs agreed:

- Diff listed the new item about a second after upload, before geocoding: no `gps` and no `geocoding_id`, with `geo_coding` and `thumbnail` still queued. The cursor from that response was kept.
- About two seconds later `Item get` returned the place, and Diff from the original cursor did too.
- After settling, Diff from the kept cursor listed the item again under `item.modify`, now with `geocoding_id`, and nothing else. A fence from a fresh cursor was empty. Late place assignment therefore reaches a client that synced in between.
- The place list gained one new entry with `item_count` 1 and no other entry changed. Diff has no place category and `list_user_event` stayed empty, so catalog changes appear only through the items.
- Deleting the fixture appeared as `item.delete`, and the place left the list once its last item was gone.

## Consequences for the app

- Places is a collection index like People, Subjects and Tags: the catalog is paged and cached per space, and a place opens as a server-filtered collection (`geocoding_id`).
- Pages request `geocoding_id`; the Info panel names an item's place from the cached catalog of its space.
- Place collections are proven by the Diff feed like tag collections: their cached pages stay current without a read once the space's Diff has applied this run. The day catalog and the place list are still read once per run, since counts and covers are not in the feed.

## Not covered

- An added photo joining an existing place (all three fixtures created a new place), moving a photo between places, and editing a location in the web app.
- Whether the Diff feed reports place renames or re-geocoding after a server language or map-data change.
- Place names in languages other than English (`geocoding_accept_language` is only sent on Diff and `list_all`).
