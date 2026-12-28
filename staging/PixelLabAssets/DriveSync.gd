extends Node
## Keeps the local working copies of Drive clips and sends them back.
## A clip is downloaded to user://drive_clips/ and opened from there, so the
## normal Save of Pixelorama works, also without network. After each save (and at
## the next start, if the app was closed too early) every copy that differs from
## what Drive has is sent. Rules:
## - a copy with changes that are not on Drive is never downloaded over;
## - a Drive file that changed meanwhile is never overwritten: the edit goes
##   beside it as a new file;
## - "sent" is said only after Drive reported the MD5 of exactly these bytes.

signal changed  ## Something the window shows is different now.
signal status(text: String, is_error: bool)

const API := preload("DriveAPI.gd")
const RETRY_SECONDS := 60.0

var api: RefCounted = API.new()
var config_path := "user://pixellab_drive.cfg"
var clips_dir := "user://drive_clips"
var folder_id := ""
## Drive file id -> {name, path, synced_md5, user_data, refused_md5}
var clips := {}
var syncing := false
var signing_in := false

var _again := false
var _sign_in_id := 0
var _told_waiting := false


func _ready() -> void:
	load_config()
	OpenSave.project_saved.connect(_on_project_saved)
	Global.project_switched.connect(_relink_restored, CONNECT_DEFERRED)
	var timer := Timer.new()
	timer.wait_time = RETRY_SECONDS
	timer.timeout.connect(sync)
	add_child(timer)
	timer.start()
	sync.call_deferred()


func load_config() -> void:
	var config := ConfigFile.new()
	if config.load(config_path) != OK:
		return
	api.client_id = config.get_value("setup", "client_id", "")
	api.client_secret = config.get_value("setup", "client_secret", "")
	folder_id = config.get_value("setup", "folder_id", "")
	api.refresh_token = config.get_value("sign_in", "refresh_token", "")
	clips = config.get_value("clips", "files", {})


func save_config() -> void:
	var config := ConfigFile.new()
	config.set_value("setup", "client_id", api.client_id)
	config.set_value("setup", "client_secret", api.client_secret)
	config.set_value("setup", "folder_id", folder_id)
	config.set_value("sign_in", "refresh_token", api.refresh_token)
	config.set_value("clips", "files", clips)
	if config.save(config_path) != OK:
		_say("The tablet could not store the Drive settings.", true)


func has_setup() -> bool:
	return api.has_setup() and not folder_id.is_empty()


## Reads the setup text: {"client_id", "client_secret", "folder_id"}.
## Returns "" or the problem.
func use_setup(text: String) -> String:
	var json := JSON.new()
	if json.parse(text) != OK or not json.data is Dictionary:
		return "This is not a Drive setup file."
	var data: Dictionary = json.data
	for key: String in ["client_id", "client_secret", "folder_id"]:
		if str(data.get(key, "")).strip_edges().is_empty():
			return "The setup file has no %s." % key
	var new_id := str(data.client_id).strip_edges()
	if new_id != api.client_id:
		api.forget_sign_in()
	api.client_id = new_id
	api.client_secret = str(data.client_secret).strip_edges()
	folder_id = str(data.folder_id).strip_edges()
	save_config()
	changed.emit()
	return ""


## Shows a code through on_code(code, address), then waits until it was entered.
func sign_in(on_code: Callable) -> void:
	_sign_in_id += 1
	var id := _sign_in_id
	signing_in = true
	await _sign_in_run(id, on_code)
	if id != _sign_in_id:
		return  # a newer sign-in or a sign-out took over
	signing_in = false
	changed.emit()
	if api.signed_in():
		sync()


func _sign_in_run(id: int, on_code: Callable) -> void:
	var res: Dictionary = await api.start_sign_in(self)
	if id != _sign_in_id:
		return
	if not res.ok or not res.json is Dictionary:
		_say("Sign-in could not start: %s" % res.error, true)
		return
	var until := Time.get_unix_time_from_system() + float(res.json.get("expires_in", 1800))
	var wait := float(res.json.get("interval", 5))
	on_code.call(str(res.json.get("user_code", "")), str(res.json.get("verification_url", "")))
	while Time.get_unix_time_from_system() < until:
		await get_tree().create_timer(wait).timeout
		if id != _sign_in_id:
			return
		var answer: String = await api.poll_sign_in(self, str(res.json.get("device_code", "")))
		if id != _sign_in_id:
			return
		match answer:
			"ok":
				save_config()
				_say("Signed in.")
				return
			"waiting", "offline":
				pass
			"slower":
				wait += 5.0
			"denied":
				_say("Google says the sign-in was refused.", true)
				return
			"expired":
				break
			_:
				_say("Sign-in failed: %s" % answer, true)
				return
	_say("The code is too old now. Tap Sign in for a new one.", true)


func sign_out() -> void:
	_sign_in_id += 1
	signing_in = false
	api.forget_sign_in()
	save_config()
	changed.emit()


## True when the local copy has something Drive does not have yet.
func is_waiting(file_id: String) -> bool:
	var clip: Dictionary = clips.get(file_id, {})
	if clip.is_empty() or not FileAccess.file_exists(clip.path):
		return false
	return FileAccess.get_md5(clip.path) != clip.synced_md5


func open_project_of(path: String) -> Variant:
	for project in Global.projects:
		if project.save_path == path:
			return project
	return null


## Opens one entry of the Drive list. Returns "" or the problem.
func open_clip(file: Dictionary) -> String:
	var id := str(file.get("id", ""))
	var clip: Dictionary = clips.get(id, {})
	if not clip.is_empty():
		var project: Variant = open_project_of(clip.path)
		if project != null:
			Global.tabs.current_tab = Global.projects.find(project)
			return ""
	var waiting := is_waiting(id)
	if not waiting and (clip.is_empty() or not FileAccess.file_exists(clip.path)
			or clip.synced_md5 != str(file.get("md5Checksum", ""))):
		var problem := await _fetch(id, file)
		if not problem.is_empty():
			return problem
		clip = clips[id]
	OpenSave.open_pxo_file(clip.path)
	var opened: Variant = open_project_of(clip.path)
	if opened == null:
		return "Pixelorama could not open this clip."
	opened.include_blended_images = true  # the finished pictures must be in the file
	opened.export_profile.directory_path = ""  # else exports would go to the working folder
	if waiting:
		sync()
	return ""


func _fetch(id: String, file: Dictionary) -> String:
	var res: Dictionary = await api.download(self, id)
	if not res.ok:
		return "Could not load the clip: %s" % res.error
	var digest := md5_of(res.bytes)
	if digest != str(file.get("md5Checksum", "")):
		return "The clip changed on Drive just now. Tap Refresh and try again."
	if is_waiting(id):  # saved while the download was running
		return "This clip has changes that are not on Drive yet."
	var path := _path_for(id, str(file.get("name", "clip.pxo")))
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var out := FileAccess.open(path + ".part", FileAccess.WRITE)
	if out == null:
		return "The tablet could not store the clip."
	out.store_buffer(res.bytes)
	var stored := out.get_error() == OK
	out.close()
	if not stored:
		return "The tablet could not store the clip. Is it full?"
	var user_data: Variant = read_user_data(path + ".part")
	if user_data == null:
		DirAccess.remove_absolute(path + ".part")
		return "This file is not a complete Pixelorama project."
	if DirAccess.rename_absolute(path + ".part", path) != OK:
		return "The tablet could not store the clip."
	clips[id] = {"name": str(file.get("name", "")), "path": path, "synced_md5": digest,
			"user_data": user_data, "refused_md5": ""}
	save_config()
	return ""


## One folder per Drive file; never a path another clip already works in.
func _path_for(id: String, file_name: String) -> String:
	if clips.has(id):
		return clips[id].path
	var used := {}
	for other: String in clips:
		used[clips[other].path] = true
	var folder := id.validate_filename()
	var path := clips_dir.path_join(folder).path_join(file_name.validate_filename())
	var n := 2
	while used.has(path):
		path = clips_dir.path_join("%s_%d" % [folder, n]).path_join(file_name.validate_filename())
		n += 1
	return path


## The tracked clip this project came from, told by its user data.
func _clip_of(project: Variant) -> Dictionary:
	if not str(project.user_data).is_empty():
		for id: String in clips:
			if clips[id].user_data == project.user_data:
				return clips[id]
	return {}


## Pixelorama restores a project after a crash without its save path. Give it
## back, so that Save goes on sending this clip instead of asking for a place.
func _relink_restored() -> void:
	for project in Global.projects:
		if not str(project.save_path).is_empty():
			continue
		var clip := _clip_of(project)
		if not clip.is_empty() and open_project_of(clip.path) == null:
			project.save_path = clip.path
			project.include_blended_images = true


func _on_project_saved() -> void:
	var paths := clips.values().map(func(clip: Dictionary) -> String: return clip.path)
	for project in Global.projects:
		if project.save_path in paths:
			project.export_profile.directory_path = ""
	var current: Variant = Global.current_project
	if not str(current.save_path).is_empty() and not current.save_path in paths \
			and not _clip_of(current).is_empty():
		Global.popup_error("This copy is NOT sent to Drive, because it was saved under "
				+ "another name or place. To send a clip back, open it from "
				+ "Drive clips and use Save, not Save As.")
	sync()


func waiting_ids() -> Array:
	return clips.keys().filter(is_waiting)


## Sends everything that waits. Calls during a run add one more round.
func sync() -> void:
	_again = true
	if syncing:
		return
	syncing = true
	var worked := false
	while _again:
		_again = false
		for id: String in waiting_ids():
			worked = true
			await _send(id)
	syncing = false
	if worked:
		_told_waiting = _told_waiting and not waiting_ids().is_empty()
		changed.emit()


func _send(id: String) -> void:
	var clip: Dictionary = clips[id]
	var bytes := FileAccess.get_file_as_bytes(clip.path)
	var digest := md5_of(bytes)
	if digest == clip.refused_md5:
		return  # already told, and nothing was saved since
	var problem := check_clip(clip.path, clip.user_data)
	if not problem.is_empty():
		clip.refused_md5 = digest
		save_config()
		_alarm("%s was NOT sent to Drive. %s" % [clip.name, problem])
		return
	if not api.signed_in():
		_wait_for_later(clip, "You are signed out of Google. "
				+ "Open Project, Drive clips and sign in.")
		return
	_say("Sending %s ..." % clip.name)
	var info: Dictionary = await api.file_info(self, id)
	var beside := false
	if info.ok and info.json is Dictionary:
		var there := str(info.json.get("md5Checksum", ""))
		beside = info.json.get("trashed", false) or there != clip.synced_md5
		if there == digest and not info.json.get("trashed", false):
			_sent(id, id, digest, clip.name)  # arrived last time, only the answer was lost
			return
	elif info.status == 404:
		beside = true
	else:
		_wait_for_later(clip, info.error)
		return
	var target := id
	var file_name: String = clip.name
	if beside:
		target = ""
		var list: Dictionary = await api.list_clips(self, folder_id)
		if not list.ok:
			_wait_for_later(clip, list.error)
			return
		for file: Dictionary in list.files:
			if str(file.get("md5Checksum", "")) == digest:
				_sent(id, str(file.id), digest, str(file.name))
				return
		file_name = "%s (tablet %s).pxo" % [file_name.get_basename(),
				Time.get_datetime_string_from_system(false, true).replace(":", "-")]
	var res: Dictionary = await api.upload(self, target, folder_id, file_name, bytes)
	if not res.ok or not res.json is Dictionary:
		_wait_for_later(clip, res.error)
		return
	if str(res.json.get("md5Checksum", "")) != digest:
		_wait_for_later(clip, "Drive did not confirm the file")
		return
	_sent(id, str(res.json.get("id", id)), digest, file_name)


func _sent(id: String, new_id: String, digest: String, file_name: String) -> void:
	var clip: Dictionary = clips[id]
	clip.synced_md5 = digest
	clip.refused_md5 = ""
	if new_id != id:
		clips.erase(id)
		clips[new_id] = clip
	clip.name = file_name
	save_config()
	_say("Sent to Drive: %s" % file_name)
	Global.notification_label("Sent to Drive")
	if new_id != id:
		_alarm("The clip on Drive was changed or removed meanwhile. Your edit is now "
				+ "beside it as a new file: %s" % file_name, false)


func _wait_for_later(clip: Dictionary, reason: String) -> void:
	_say("%s is saved on the tablet, but NOT on Drive yet (%s). I keep trying."
			% [clip.name, reason], true)
	if api.sign_in_lost:
		api.sign_in_lost = false
		save_config()
		_told_waiting = true
		_alarm("Google asks you to sign in again. Your edit is safe on the tablet. "
				+ "Open Project, Drive clips and sign in.")
	elif not _told_waiting:
		_told_waiting = true
		Global.notification_label("Not on Drive yet, I keep trying")


func _say(text: String, is_error := false) -> void:
	status.emit(text, is_error)


func _alarm(text: String, is_error := true) -> void:
	_say(text, is_error)
	Global.popup_error(text)


static func md5_of(bytes: PackedByteArray) -> String:
	var hash := HashingContext.new()
	hash.start(HashingContext.HASH_MD5)
	if not bytes.is_empty():
		hash.update(bytes)
	return hash.finish().hex_encode()


static func _read_project(zip: ZIPReader) -> Variant:
	if not zip.file_exists("data.json"):
		return null
	var data: Variant = JSON.parse_string(zip.read_file("data.json").get_string_from_utf8())
	return data if data is Dictionary and data.get("frames") is Array else null


## The project's user data ("" when it has none), or null: not a whole project.
static func read_user_data(path: String) -> Variant:
	var zip := ZIPReader.new()
	if zip.open(path) != OK:
		return null
	var data: Variant = _read_project(zip)
	zip.close()
	return null if data == null else str(data.get("user_data", ""))


## Whether the receiver can read this file: whole, same user data, and the
## finished picture of every frame. Returns "" or the problem.
static func check_clip(path: String, user_data: String) -> String:
	var zip := ZIPReader.new()
	if zip.open(path) != OK:
		return "The saved file is damaged. Please save it again."
	var data: Variant = _read_project(zip)
	var problem := ""
	if data == null or data.frames.is_empty():
		problem = "The saved file is damaged. Please save it again."
	elif str(data.get("user_data", "")) != user_data:
		problem = "Its User data (Project, Project properties) was changed. " \
				+ "The PC needs it to know the clip. Please put it back and save again."
	else:
		var size := int(data.get("size_x", 0)) * int(data.get("size_y", 0)) * 4
		for i in range(data.frames.size()):
			var picture := "image_data/final_images/%d" % (i + 1)
			if not zip.file_exists(picture) or zip.read_file(picture).size() != size:
				problem = "The finished picture of frame %d is missing. " % (i + 1) \
						+ "Please save it again."
				break
	zip.close()
	return problem
