extends RefCounted
## Pure helper logic for the PixelLab dialog — kept static and Global-free
## so it stays testable headless (src/pixellab_utiltest.gd).

const ROTATIONS_TAG := "rotations"
## PixelLab's rotation direction order; also the tie-break for browser rows
## that share an animation name.
const DIRECTION_ORDER := [
	"south", "west", "east", "north",
	"south-east", "south-west", "north-east", "north-west",
]


## Maps aseprite tag names to /save-to-asset targets from an asset detail
## response (works for both characters and objects — same animations[] shape).
## detail.animations[] = [{animation_type, animation_group_id,
## directions: [{direction, frame_count, frames}]}]. PixelLab aseprite exports
## tag each animation-direction as "<animation_type>-<direction>".
## kind: "character" or "object" (the save-to-asset target prefix).
## Result: {tag_name: target_string} — "rotations" maps to a marker
## "rotations:<kind>:<asset_id>" when the asset has state rotations
## (detail.directions > 0): saving them back is expanded per direction from a
## fresh spritesheet layout at save time (see rotations_plan). Empty string
## when the asset has no rotations at all.
static func build_tag_target_map(detail: Dictionary, asset_id: String,
		kind := "character") -> Dictionary:
	var map := {}
	map[ROTATIONS_TAG] = ""
	for anim in detail.get("animations", []):
		var group_id: String = str(anim.get("animation_group_id", ""))
		var raw_type: String = str(anim.get("animation_type", ""))
		if raw_type.is_empty():
			continue
		# PixelLab's aseprite exporter derives tag names from the animation
		# type: strips the "custom-" prefix, underscores spaces, truncates to
		# 16 chars, then appends "-<direction>" (verified against a real
		# The Producer export: "The_character_tu-west"). Register BOTH the
		# truncated and full forms so either tag style matches.
		var base := raw_type
		if base.begins_with("custom-"):
			base = base.substr(7)
		var underscored := base.replace(" ", "_")
		for direction in anim.get("directions", []):
			var dir_name: String = str(direction.get("direction", ""))
			if dir_name.is_empty():
				continue
			var target := ""
			if group_id.is_empty():
				target = "%s:%s:%s" % [kind, asset_id, dir_name]
			else:
				target = "%s:%s:%s:%s" % [kind, asset_id, dir_name, group_id]
			map[underscored.substr(0, 16) + "-" + dir_name] = target
			map[underscored + "-" + dir_name] = target
	# State rotations: the detail carries only the COUNT (directions: 4), the
	# ORDER lives in the spritesheet layout — fetched and validated at save
	# time. The marker form keeps every string-based map consumer working.
	if int(detail.get("directions", 0)) > 0:
		map[ROTATIONS_TAG] = "rotations:%s:%s" % [kind, asset_id]
	return map


## True when some project tag is the rotations tag AND the pull-time map gave
## it a rotations marker (i.e. the asset actually has state rotations).
static func has_mapped_rotations(tags: Array, map: Dictionary) -> bool:
	for tag in tags:
		if str(_tag_field(tag, "name", "")) == ROTATIONS_TAG \
				and str(map.get(ROTATIONS_TAG, "")).begins_with("rotations:"):
			return true
	return false


## Plans a whole-project save-back: one job per project tag that has a cloud
## target in the pull-time map. tags = project.animation_tags entries with
## {name, from, to}; map = the tag->target map stored in pixellab_source.
## Returns [{tag_name, target, from, to, frame_count}] in tag order.
## The "rotations" marker target ("rotations:<kind>:<id>") is skipped here —
## it expands per direction via rotations_plan (needs a fresh layout).
## Tags the map does not know (added after the pull) are skipped too.
static func collect_save_jobs(tags: Array, map: Dictionary) -> Array:
	var jobs: Array = []
	for tag in tags:
		var tag_name: String = str(_tag_field(tag, "name", ""))
		var target: String = str(map.get(tag_name, ""))
		if target.is_empty() or target.begins_with("rotations:"):
			continue
		var from := int(_tag_field(tag, "from", 0))
		var to := int(_tag_field(tag, "to", 0))
		if from < 1 or to < from:
			continue
		jobs.append({"tag_name": tag_name, "target": target,
				"from": from, "to": to, "frame_count": to - from + 1})
	return jobs


## Plans the rotations save-back from a FRESH spritesheet layout. PixelLab
## rotations rows are flat — exactly one frame per direction, in the order
## listed ("frame_count" == directions count; verified pixel-level against two
## real exports, see src/pixellab_mapdiag.gd VERDICT-ORDER). Each project frame
## in the rotations tag maps to "<kind>:<asset_id>:<direction>" — the
## documented rotation target form of /save-to-asset.
## marker: the pull-time map entry ("rotations:<kind>:<asset_id>").
## from/to: the project rotations tag's inclusive frame bounds.
## layout: the parsed layout JSON from a fresh spritesheet download.
## stored_directions: the order recorded at pull time (may be empty when the
## pull could not fetch a layout — then no order drift check is possible).
## canvas: the asset's rotation canvas from its detail ("size") — sheet cells
## are sized to the export's LARGEST frame, so for mixed-canvas assets each
## rotation job carries the true canvas and the push crops to it (verified
## live: cropped cells wrote 0 changed pixels against 128x128 targets).
## Returns {ok, error, jobs} — jobs share the collect_save_jobs shape plus
## "direction"; on ok=false, error says what to fix and jobs is [].
## ponytail: order drift between pull and save is only caught when the pull
## stored directions (rotations_directions in pixellab_source); the upgrade
## path is always storing them at pull and failing closed here.
static func rotations_plan(marker: String, from: int, to: int, layout: Dictionary,
		stored_directions: Array, canvas: Dictionary = {}) -> Dictionary:
	var no := {"ok": false, "error": "", "jobs": []}
	var parts := marker.split(":")
	if parts.size() != 3 or parts[0] != "rotations" or str(parts[2]).is_empty():
		no["error"] = "rotations marker is malformed (%s)" % marker
		return no
	var kind := str(parts[1])
	var asset_id := str(parts[2])
	var sheet: Dictionary = layout.get("spritesheet", {}) if layout is Dictionary else {}
	var rows: Array = sheet.get("rows", []) if sheet is Dictionary else []
	var rot_row: Variant = null
	for row in rows:
		if row is Dictionary and str(row.get("type", "")) == "rotations":
			rot_row = row
			break
	if rot_row == null:
		no["error"] = "the fresh spritesheet layout has no rotations row"
		return no
	var dirs: Array = rot_row.get("directions", [])
	var span := to - from + 1
	if dirs.is_empty():
		no["error"] = "the fresh spritesheet layout lists no rotation directions"
		return no
	if span != dirs.size():
		no["error"] = "rotations frame count changed since the pull: the project tag has %d frames, the cloud layout has %d directions" % [span, dirs.size()]
		return no
	if not stored_directions.is_empty() and stored_directions != dirs:
		no["error"] = "rotation direction order changed since the pull (was %s, now %s) — re-pull the asset before saving rotations back" % [stored_directions, dirs]
		return no
	var jobs: Array = []
	for i in range(dirs.size()):
		var dir_name := str(dirs[i])
		if dir_name.is_empty():
			no["error"] = "the fresh spritesheet layout has an unnamed rotation direction (index %d)" % i
			return no
		# One-direction objects take the bare object:<id> form ("a one-direction
		# object needs no direction" — spec target syntax).
		var target := "%s:%s" % [kind, asset_id] \
				if (kind == "object" and dirs.size() == 1) \
				else "%s:%s:%s" % [kind, asset_id, dir_name]
		jobs.append({"tag_name": ROTATIONS_TAG, "direction": dir_name,
				"target": target, "canvas": canvas,
				"from": from + i, "to": from + i, "frame_count": 1})
	return {"ok": true, "error": "", "jobs": jobs}


## Reads the rotation direction order out of a spritesheet layout (the shape
## download_spritesheet returns in "layout"). Empty array when absent.
static func layout_rotations_directions(layout: Dictionary) -> Array:
	if not (layout is Dictionary):
		return []
	var sheet: Dictionary = layout.get("spritesheet", {})
	if not (sheet is Dictionary):
		return []
	for row in sheet.get("rows", []):
		if row is Dictionary and str(row.get("type", "")) == "rotations":
			var dirs: Array = row.get("directions", [])
			if not dirs.is_empty():
				return dirs
	return []


## Reads a field from either a real AnimationTag object or a plain Dictionary
## (tests pass dicts; the dialog passes AnimationTags). Object.get() takes no
## default argument and returns null for a missing property, so the fallback
## is applied here for both shapes.
static func _tag_field(tag: Variant, key: String, fallback: Variant) -> Variant:
	if tag is Dictionary:
		return tag.get(key, fallback)
	var value: Variant = tag.get(key)
	return fallback if value == null else value


## Frame-count pre-check against a FRESH asset detail response. PixelLab only
## accepts a save when the frame count matches what is stored, so check before
## pushing anything. Returns [] when every job matches (or cannot be judged —
## the server still validates); otherwise [{tag_name, expected, actual}].
## Target syntax "<kind>:<id>:<direction>[:<group>]" is parsed to find the
## matching detail.animations entry (by group id + direction).
static func count_mismatches(jobs: Array, detail: Dictionary) -> Array:
	# Index the detail once: "<group_id>:<direction>" -> frame_count.
	var counts := {}
	for anim in detail.get("animations", []):
		var group: String = str(anim.get("animation_group_id", ""))
		for direction in anim.get("directions", []):
			var dir_name: String = str(direction.get("direction", ""))
			if not dir_name.is_empty():
				counts["%s:%s" % [group, dir_name]] = int(direction.get("frame_count", 0))
	var problems: Array = []
	for job in jobs:
		if job.has("direction"):
			continue  # rotations job — validated against the fresh layout by rotations_plan
		var parts := str(job["target"]).split(":")
		if parts.size() < 3:
			continue  # object:<id> form or malformed — let the server judge
		var key := "%s:%s" % [parts[3] if parts.size() > 3 else "", parts[2]]
		if not counts.has(key):
			continue
		var expected := int(counts[key])
		var actual := int(job["frame_count"])
		if actual != expected:
			problems.append({"tag_name": job["tag_name"],
					"expected": expected, "actual": actual})
	return problems


## Extracts the frames a save replaced (previous_frames in the response body,
## an array of Base64Image dicts) into raw PNG byte arrays, ready to push back
## to the same target as an undo. Empty array when the body carries none.
static func previous_frames_to_pngs(body: Dictionary) -> Array:
	var pngs: Array = []
	for frame in body.get("previous_frames", []):
		var b64 := ""
		if frame is Dictionary:
			b64 = str(frame.get("base64", ""))
		elif frame is String:
			b64 = frame  # tolerate a bare base64 string
		if b64.is_empty():
			continue
		var decoded := Marshalls.base64_to_raw(b64)
		if not decoded.is_empty():
			pngs.append(decoded)
	return pngs


## Groups list items into display rows for the browser. items = list entries
## with at least {id, name, group_id?}. Returns an ordered array of
## {header: String, items: Array[Dictionary]}; groups keep first-seen order,
## keyless assets land in "Ungrouped".
static func grouped_rows(items: Array) -> Array:
	var order: Array = []
	var buckets := {}
	for item in items:
		var group_id: String = str(item.get("group_id", ""))
		var key := group_id if not group_id.is_empty() else "ungrouped"
		if not buckets.has(key):
			buckets[key] = []
			order.append(key)
		buckets[key].append(item)
	var rows: Array = []
	for key in order:
		var members: Array = buckets[key]
		var label := "Ungrouped"
		if key != "ungrouped":
			# Group display name: the longest common prefix of member names,
			# trimmed to something readable; fall back to the short id.
			label = _common_prefix_names(members)
			if label.is_empty():
				label = "Project " + key.substr(0, 8)
		rows.append({"header": label, "items": members})
	return rows


static func _common_prefix_names(members: Array) -> String:
	var names: Array = []
	for m in members:
		var raw_name: Variant = m.get("name")
		names.append("" if raw_name == null else str(raw_name))
	if names.is_empty():
		return ""
	var prefix: String = names[0]
	for n in names:
		while not n.begins_with(prefix) and not prefix.is_empty():
			prefix = prefix.substr(0, prefix.length() - 1)
	return prefix.strip_edges()


## Collects distinct non-empty tag folders across items. Returns [] when NO
## item carries any tag (caller skips the folder screen straight to categories).
## Otherwise returns [{key, label, count}] starting with __all__, then sorted
## tags, and __untagged__ at the end if any item lacks non-empty tags.
static func collect_tag_folders(items: Array) -> Array:
	var tag_counts := {}
	var untagged_count := 0
	for item in items:
		if not (item is Dictionary):
			continue
		var raw_tags: Variant = item.get("tags")
		var seen_for_item := {}
		if raw_tags is Array:
			for raw_t in raw_tags:
				if raw_t == null:
					continue
				var t := str(raw_t).strip_edges()
				if not t.is_empty() and not seen_for_item.has(t):
					seen_for_item[t] = true
					tag_counts[t] = int(tag_counts.get(t, 0)) + 1
		if seen_for_item.is_empty():
			untagged_count += 1
	if tag_counts.is_empty():
		return []
	var folders: Array = [{"key": "__all__", "label": "All assets", "count": items.size()}]
	var sorted_tags: Array = tag_counts.keys()
	sorted_tags.sort_custom(name_before)
	for t in sorted_tags:
		folders.append({"key": t, "label": t, "count": int(tag_counts[t])})
	if untagged_count > 0:
		folders.append({"key": "__untagged__", "label": "Untagged", "count": untagged_count})
	return folders


## Filters items to those belonging to folder_key ("__all__", "__untagged__",
## or a tag name).
static func filter_items_by_folder(items: Array, folder_key: String) -> Array:
	if folder_key.is_empty() or folder_key == "__all__":
		return items.duplicate()
	var out: Array = []
	for item in items:
		if not (item is Dictionary):
			continue
		var raw_tags: Variant = item.get("tags")
		var clean_tags: Array = []
		if raw_tags is Array:
			for raw_t in raw_tags:
				if raw_t != null:
					var t := str(raw_t).strip_edges()
					if not t.is_empty():
						clean_tags.append(t)
		if folder_key == "__untagged__":
			if clean_tags.is_empty():
				out.append(item)
		elif clean_tags.has(folder_key):
			out.append(item)
	return out


## Groups list items for the hierarchical ASSETS browser level.
## Items with a non-empty group_id bucket together preserving first-seen order;
## items without a group_id remain standalone 1-state asset entries.
## Returns [{name, group_id, preview_url, states}].
static func group_assets_for_browser(items: Array) -> Array:
	var order: Array = []  # [{"grouped": bool, "key": String, "item": Dictionary}]
	var buckets := {}
	for item in items:
		if not (item is Dictionary):
			continue
		var raw_gid: Variant = item.get("group_id")
		var gid := "" if raw_gid == null else str(raw_gid).strip_edges()
		if gid.is_empty():
			order.append({"grouped": false, "item": item})
		else:
			if not buckets.has(gid):
				buckets[gid] = []
				order.append({"grouped": true, "key": gid})
			buckets[gid].append(item)
	var entries: Array = []
	for slot in order:
		var states: Array
		var gid := ""
		var asset_name := ""
		if slot["grouped"]:
			gid = slot["key"]
			states = buckets[gid]
			asset_name = _common_prefix_names(states)
			if asset_name.is_empty():
				for m in states:
					var raw_n: Variant = m.get("name")
					if raw_n != null and not str(raw_n).strip_edges().is_empty():
						asset_name = str(raw_n).strip_edges()
						break
			if asset_name.is_empty():
				asset_name = "Project " + gid.substr(0, 8)
		else:
			var item: Dictionary = slot["item"]
			states = [item]
			var raw_n: Variant = item.get("name")
			asset_name = "(unnamed)" if raw_n == null or str(raw_n).strip_edges().is_empty() else str(raw_n)
		var preview := ""
		for st in states:
			var raw_p: Variant = st.get("preview_url")
			if raw_p != null and not str(raw_p).is_empty():
				preview = str(raw_p)
				break
		entries.append({
			"name": asset_name,
			"group_id": gid,
			"preview_url": preview,
			"states": states,
		})
	return entries


## Alphabetical order shared by every browser list: natural (2 before 10) and
## case-insensitive. Comparator form for Array.sort_custom.
static func name_before(a: String, b: String) -> bool:
	return a.naturalnocasecmp_to(b) < 0


## Stable alphabetical sort by the String key() returns. Rows with equal keys
## keep their incoming order — Godot's sort_custom is not stable, so the
## original index is the last tie-break.
static func sorted_by_key(items: Array, key: Callable) -> Array:
	var keyed: Array = []
	for i in range(items.size()):
		keyed.append([str(key.call(items[i])), i, items[i]])
	keyed.sort_custom(_keyed_before)
	var out: Array = []
	for entry in keyed:
		out.append(entry[2])
	return out


static func _keyed_before(a: Array, b: Array) -> bool:
	var order: int = str(a[0]).naturalnocasecmp_to(str(b[0]))
	return order < 0 if order != 0 else int(a[1]) < int(b[1])


## Assets level: groups A→Z by display name.
static func sort_asset_groups(groups: Array) -> Array:
	return sorted_by_key(groups, func(g: Dictionary) -> String: return str(g.get("name", "")))


## The label a state row shows: its state_name, else the asset's own name.
static func state_row_label(item: Dictionary) -> String:
	var raw_state: Variant = item.get("state_name")
	var state_label := "" if raw_state == null else str(raw_state)
	if not state_label.is_empty():
		return state_label
	var raw_name: Variant = item.get("name")
	return "" if raw_name == null else str(raw_name)


## States level: A→Z by the label the row shows.
static func sort_states(states: Array) -> Array:
	return sorted_by_key(states, state_row_label)


## Position of a direction in PixelLab's rotation order; directions outside
## that order rank after every listed one.
static func direction_rank(direction: String) -> int:
	var rank := DIRECTION_ORDER.find(direction)
	return rank if rank >= 0 else DIRECTION_ORDER.size()


## Animation level: the Rotations / Base image leaf stays first (the pinned
## row, like "All assets"); animation leaves follow A→Z by label, and leaves
## sharing a label keep the rotation direction order.
static func sort_animation_leaves(leaves: Array) -> Array:
	var pinned: Array = []
	var keyed: Array = []
	for leaf in leaves:
		if str(leaf.get("kind", "")) == "rotations":
			pinned.append(leaf)
		else:
			keyed.append([str(leaf.get("label", "")),
					direction_rank(str(leaf.get("direction", ""))), keyed.size(), leaf])
	keyed.sort_custom(_leaf_before)
	var out: Array = pinned.duplicate()
	for entry in keyed:
		out.append(entry[3])
	return out


static func _leaf_before(a: Array, b: Array) -> bool:
	var order: int = str(a[0]).naturalnocasecmp_to(str(b[0]))
	if order != 0:
		return order < 0
	if int(a[1]) != int(b[1]):
		return int(a[1]) < int(b[1])
	return int(a[2]) < int(b[2])


## Browser search, Pixelorama-style: the query's letters must appear in order
## (gaps allowed), case-insensitive — the rule of Preferences' search and
## Project Properties' "Filter by name". An empty query matches everything.
static func search_matches(row_text: String, query: String) -> bool:
	var q := query.strip_edges()
	return q.is_empty() or q.is_subsequence_ofn(row_text)


## Produces a human-readable label for an animation entry from display_name,
## animation_type (stripping leading "custom-"), or description.
static func clean_animation_label(anim: Dictionary) -> String:
	var raw_dn: Variant = anim.get("display_name")
	if raw_dn != null:
		var dn := str(raw_dn).strip_edges()
		if not dn.is_empty():
			return dn
	var raw_at: Variant = anim.get("animation_type")
	if raw_at != null:
		var at := str(raw_at)
		if at.begins_with("custom-"):
			at = at.substr(7)
		at = at.strip_edges()
		if not at.is_empty():
			return at
	var raw_desc: Variant = anim.get("description")
	if raw_desc != null:
		var desc := str(raw_desc).strip_edges()
		if not desc.is_empty():
			return desc
	return "Animation"


## Builds a Pixelorama AnimationTag name for a single pulled animation-direction.
static func make_animation_tag_name(label: String, direction: String) -> String:
	var base := label.strip_edges().replace(" ", "_")
	if base.is_empty():
		base = "anim"
	if base.length() > 32:
		base = base.substr(0, 32)
	if not direction.is_empty() and direction != "unknown":
		return base + "-" + direction
	return base


## Extracts ordered rotation/base-image entries [{direction, url}] from an asset
## detail dict (checking rotation_urls, then storage_urls, then preview_url).
static func extract_rotation_entries(detail: Dictionary) -> Array:
	for candidate in [detail.get("rotation_urls"), detail.get("storage_urls")]:
		if not (candidate is Dictionary) or candidate.is_empty():
			continue
		var entries: Array = []
		var used := {}
		for dir in DIRECTION_ORDER:
			if candidate.has(dir):
				var raw_url: Variant = candidate[dir]
				if raw_url is String and not raw_url.is_empty():
					entries.append({"direction": dir, "url": raw_url})
					used[dir] = true
		var remaining: Array = []
		for k in candidate.keys():
			var ks := "" if k == null else str(k)
			if not ks.is_empty() and not used.has(ks):
				remaining.append(ks)
		remaining.sort()
		for dir in remaining:
			var raw_url: Variant = candidate.get(dir)
			if raw_url is String and not raw_url.is_empty():
				entries.append({"direction": dir, "url": raw_url})
		if not entries.is_empty():
			return entries
	var raw_prev: Variant = detail.get("preview_url")
	if raw_prev is String and not raw_prev.is_empty():
		return [{"direction": "south", "url": raw_prev}]
	return []


## Extracts selectable leaf items (Rotations/Base image + per-animation-direction)
## from an asset detail response.
static func extract_animation_leaves(detail: Dictionary, asset_id: String,
		kind := "character") -> Array:
	var leaves: Array = []
	var rots := extract_rotation_entries(detail)
	if not rots.is_empty():
		var dirs_array: Array = []
		var urls_array: Array = []
		for r in rots:
			dirs_array.append(r["direction"])
			urls_array.append(r["url"])
		var raw_size: Variant = detail.get("size")
		leaves.append({
			"kind": "rotations",
			"label": "Base image" if (kind == "object" and rots.size() == 1) else "Rotations",
			"direction": "",
			"directions": dirs_array,
			"tag_name": ROTATIONS_TAG,
			"target": "rotations:%s:%s" % [kind, asset_id],
			"frame_count": rots.size(),
			"frame_urls": urls_array,
			"preview_url": urls_array[0],
			"size": raw_size if raw_size is Dictionary else {},
		})
	var raw_anims: Variant = detail.get("animations")
	if raw_anims is Array:
		for anim in raw_anims:
			if not (anim is Dictionary):
				continue
			var raw_gid: Variant = anim.get("animation_group_id")
			var group_id := "" if raw_gid == null else str(raw_gid)
			var label := clean_animation_label(anim)
			var raw_dirs: Variant = anim.get("directions")
			if not (raw_dirs is Array):
				continue
			for dir_entry in raw_dirs:
				if not (dir_entry is Dictionary):
					continue
				var raw_dir: Variant = dir_entry.get("direction")
				var dir_name := "" if raw_dir == null else str(raw_dir)
				var raw_frames: Variant = dir_entry.get("frames")
				if not (raw_frames is Array) or raw_frames.is_empty():
					var raw_stor: Variant = dir_entry.get("storage_urls")
					if raw_stor is Dictionary:
						raw_frames = raw_stor.get("frames")
				var frame_urls: Array = []
				if raw_frames is Array:
					for u in raw_frames:
						if u != null and not str(u).is_empty():
							frame_urls.append(str(u))
				var fcount := frame_urls.size() if not frame_urls.is_empty() \
						else int(dir_entry.get("frame_count", anim.get("frame_count", 0)))
				var target := ""
				if group_id.is_empty():
					if dir_name.is_empty():
						target = "%s:%s" % [kind, asset_id]
					else:
						target = "%s:%s:%s" % [kind, asset_id, dir_name]
				else:
					target = "%s:%s:%s:%s" % [kind, asset_id, dir_name, group_id]
				leaves.append({
					"kind": "animation",
					"label": label,
					"direction": dir_name,
					"tag_name": make_animation_tag_name(label, dir_name),
					"target": target,
					"animation_group_id": group_id,
					"frame_count": fcount,
					"frame_urls": frame_urls,
					"preview_url": frame_urls[0] if not frame_urls.is_empty() else "",
				})
	return leaves


## Plans rotations save-back directly from stored direction order (no spritesheet
## layout fetch required — used for per-animation PNG pulls).
static func direct_rotations_plan(marker: String, from: int, to: int,
		directions: Array, canvas: Dictionary = {}) -> Dictionary:
	var no := {"ok": false, "error": "", "jobs": []}
	var parts := marker.split(":")
	if parts.size() != 3 or parts[0] != "rotations" or str(parts[2]).is_empty():
		no["error"] = "rotations marker is malformed (%s)" % marker
		return no
	var kind := str(parts[1])
	var asset_id := str(parts[2])
	if directions.is_empty():
		no["error"] = "rotations direction list is empty"
		return no
	var span := to - from + 1
	if span != directions.size():
		no["error"] = "rotations frame count changed since the pull: the project tag has %d frames, expected %d directions" % [span, directions.size()]
		return no
	var jobs: Array = []
	for i in range(directions.size()):
		if directions[i] == null:
			no["error"] = "unnamed rotation direction at index %d" % i
			return no
		var dir_name := str(directions[i])
		if dir_name.is_empty():
			no["error"] = "unnamed rotation direction at index %d" % i
			return no
		var target := "%s:%s" % [kind, asset_id] \
				if (kind == "object" and (directions.size() == 1 or dir_name == "unknown")) \
				else "%s:%s:%s" % [kind, asset_id, dir_name]
		jobs.append({
			"tag_name": ROTATIONS_TAG,
			"direction": dir_name,
			"target": target,
			"canvas": canvas,
			"from": from + i,
			"to": from + i,
			"frame_count": 1,
		})
	return {"ok": true, "error": "", "jobs": jobs}


## Stitches an array of Images side-by-side into a horizontal strip (centered
## inside uniform max cell dimensions). Returns null for empty/zero-size input.
static func stitch_horizontal_strip(images: Array) -> Image:
	if images.is_empty():
		return null
	var cell_w := 0
	var cell_h := 0
	for item in images:
		if not (item is Image):
			continue
		cell_w = maxi(cell_w, item.get_width())
		cell_h = maxi(cell_h, item.get_height())
	if cell_w <= 0 or cell_h <= 0:
		return null
	var strip := Image.create_empty(cell_w * images.size(), cell_h, false, Image.FORMAT_RGBA8)
	for i in range(images.size()):
		if not (images[i] is Image):
			continue
		var img: Image = images[i].duplicate()
		if img.get_format() != Image.FORMAT_RGBA8:
			img.convert(Image.FORMAT_RGBA8)
		@warning_ignore("integer_division")
		var ox := (cell_w - img.get_width()) / 2
		@warning_ignore("integer_division")
		var oy := (cell_h - img.get_height()) / 2
		strip.blit_rect(img, Rect2i(0, 0, img.get_width(), img.get_height()),
				Vector2i(i * cell_w + ox, oy))
	return strip
