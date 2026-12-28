extends RefCounted
## Google Drive client for the "Drive clips" window: sign-in with a short code
## (OAuth device flow) and the few Drive v3 calls it needs.
## Only the narrow drive.file scope is used. It covers files that were made by
## the same Google Cloud project, never the whole Drive.
## Signing out only forgets the token here. Google's revoke call must never be
## used: it ends EVERY sign-in of that Google Cloud project, also the one of the
## program on the PC that sends the clips.

const SCOPE := "https://www.googleapis.com/auth/drive.file"
const TIMEOUT_SECONDS := 60.0
const LIST_PAGES_MAX := 20
const FILE_FIELDS := "id,name,md5Checksum,modifiedTime,trashed"

var auth_base := "https://oauth2.googleapis.com"
var api_base := "https://www.googleapis.com"
var retry_delays: Array = [1.0, 3.0]  # waits between tries after a passing failure
var client_id := ""
var client_secret := ""
var refresh_token := ""
var sign_in_lost := false  # Google no longer accepts the saved sign-in

var _access_token := ""
var _access_until := 0.0


func has_setup() -> bool:
	return not client_id.is_empty() and not client_secret.is_empty()


func signed_in() -> bool:
	return has_setup() and not refresh_token.is_empty()


func forget_sign_in() -> void:
	refresh_token = ""
	_access_token = ""
	_access_until = 0.0


## One HTTP call, tried again after passing failures (no network, 429, 5xx).
## Returns {ok, status, json, bytes, headers, error}.
func _http(parent: Node, method: HTTPClient.Method, url: String,
		headers := PackedStringArray(), body := PackedByteArray()) -> Dictionary:
	var res := {}
	for attempt in range(retry_delays.size() + 1):
		if attempt > 0:
			await parent.get_tree().create_timer(retry_delays[attempt - 1]).timeout
		res = await _http_once(parent, method, url, headers, body)
		if res.status != 0 and res.status != 429 and res.status < 500:
			break
	return res


func _http_once(parent: Node, method: HTTPClient.Method, url: String,
		headers: PackedStringArray, body: PackedByteArray) -> Dictionary:
	var out := {"ok": false, "status": 0, "json": null, "bytes": PackedByteArray(),
			"headers": {}, "error": "no connection"}
	var http := HTTPRequest.new()
	http.timeout = TIMEOUT_SECONDS
	parent.add_child(http)
	if http.request_raw(url, headers, method, body) != OK:
		http.queue_free()
		return out
	var result: Array = await http.request_completed
	http.queue_free()
	if result[0] != HTTPRequest.RESULT_SUCCESS:
		return out
	out.status = result[1]
	out.bytes = result[3]
	for line: String in result[2]:
		out.headers[line.get_slice(":", 0).strip_edges().to_lower()] = \
				line.substr(line.find(":") + 1).strip_edges()
	if str(out.headers.get("content-type", "")).begins_with("application/json"):
		out.json = JSON.parse_string(out.bytes.get_string_from_utf8())
	out.ok = out.status >= 200 and out.status < 300
	out.error = "" if out.ok else _error_text(out.json, out.status)
	return out


func _error_text(json: Variant, status: int) -> String:
	if json is Dictionary:
		var error: Variant = json.get("error", "")
		if error is Dictionary:
			return str(error.get("message", "HTTP %d" % status))
		if not str(error).is_empty():
			return str(error)
	return "HTTP %d" % status


func _form(parent: Node, path: String, fields: Dictionary) -> Dictionary:
	var parts := PackedStringArray()
	for key: String in fields:
		parts.append(key + "=" + str(fields[key]).uri_encode())
	return await _http(parent, HTTPClient.METHOD_POST, auth_base + path,
			PackedStringArray(["Content-Type: application/x-www-form-urlencoded"]),
			"&".join(parts).to_utf8_buffer())


## json: {device_code, user_code, verification_url, expires_in, interval}
func start_sign_in(parent: Node) -> Dictionary:
	return await _form(parent, "/device/code", {"client_id": client_id, "scope": SCOPE})


## Asks once whether the code was entered: "ok", "waiting", "slower", "denied",
## "expired", "offline", or Google's own error text.
func poll_sign_in(parent: Node, device_code: String) -> String:
	var res := await _form(parent, "/token", {
		"client_id": client_id, "client_secret": client_secret, "device_code": device_code,
		"grant_type": "urn:ietf:params:oauth:grant-type:device_code"})
	if res.ok and res.json is Dictionary and res.json.has("refresh_token"):
		_take_token(res.json)
		refresh_token = str(res.json.refresh_token)
		sign_in_lost = false
		return "ok"
	if res.status == 0 or res.status >= 500:
		return "offline"
	match res.error:
		"authorization_pending":
			return "waiting"
		"slow_down":
			return "slower"
		"access_denied":
			return "denied"
		"expired_token":
			return "expired"
	return res.error if not res.ok else "Google sent no lasting sign-in"


func _take_token(json: Dictionary) -> void:
	_access_token = str(json.get("access_token", ""))
	_access_until = Time.get_unix_time_from_system() + float(json.get("expires_in", 0)) - 60.0


## "" when a usable access token is ready, else the reason.
func _ensure_token(parent: Node) -> String:
	if not signed_in():
		return "not signed in"
	if not _access_token.is_empty() and Time.get_unix_time_from_system() < _access_until:
		return ""
	var res := await _form(parent, "/token", {"client_id": client_id,
			"client_secret": client_secret, "refresh_token": refresh_token,
			"grant_type": "refresh_token"})
	if res.ok and res.json is Dictionary:
		_take_token(res.json)
		return ""
	if res.error == "invalid_grant":
		forget_sign_in()
		sign_in_lost = true
		return "Google asks you to sign in again"
	return res.error


func _call(parent: Node, method: HTTPClient.Method, url: String,
		headers := PackedStringArray(), body := PackedByteArray()) -> Dictionary:
	var res := {}
	for attempt in range(2):
		var problem := await _ensure_token(parent)
		if not problem.is_empty():
			return {"ok": false, "status": 0, "json": null, "bytes": PackedByteArray(),
					"headers": {}, "error": problem}
		var full := PackedStringArray(headers)
		full.append("Authorization: Bearer " + _access_token)
		res = await _http(parent, method, url, full, body)
		if res.status != 401:
			break
		_access_token = ""  # ended early: get a new one and try once more
	return res


## The .pxo files in the folder, A to Z. Returns {ok, files, error}.
func list_clips(parent: Node, folder_id: String) -> Dictionary:
	var files: Array = []
	var page := ""
	for i in range(LIST_PAGES_MAX):
		var query := "'%s' in parents and trashed = false" % folder_id
		var url := api_base + "/drive/v3/files?pageSize=200&q=" + query.uri_encode() \
				+ "&fields=" + ("nextPageToken,files(%s)" % FILE_FIELDS).uri_encode()
		if not page.is_empty():
			url += "&pageToken=" + page.uri_encode()
		var res := await _call(parent, HTTPClient.METHOD_GET, url)
		if not res.ok or not res.json is Dictionary:
			return {"ok": false, "files": [], "error": res.error}
		for file: Dictionary in res.json.get("files", []):
			if str(file.get("name", "")).to_lower().ends_with(".pxo"):
				files.append(file)
		page = str(res.json.get("nextPageToken", ""))
		if page.is_empty():
			break
	files.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return str(a.name).naturalnocasecmp_to(str(b.name)) < 0)
	return {"ok": true, "files": files, "error": ""}


func file_info(parent: Node, file_id: String) -> Dictionary:
	return await _call(parent, HTTPClient.METHOD_GET, api_base + "/drive/v3/files/"
			+ file_id.uri_encode() + "?fields=" + FILE_FIELDS.uri_encode())


func download(parent: Node, file_id: String) -> Dictionary:
	return await _call(parent, HTTPClient.METHOD_GET,
			api_base + "/drive/v3/files/" + file_id.uri_encode() + "?alt=media")


## New content for file_id. With file_id "" a new file in folder_id is made.
## Google swaps the content only after the last byte, so a broken upload leaves
## the old file whole. json of the result: FILE_FIELDS of the file.
func upload(parent: Node, file_id: String, folder_id: String, name: String,
		bytes: PackedByteArray) -> Dictionary:
	var url := api_base + "/upload/drive/v3/files"
	var meta := {}
	var method := HTTPClient.METHOD_POST
	if file_id.is_empty():
		meta = {"name": name, "parents": [folder_id]}
	else:
		url += "/" + file_id.uri_encode()
		method = HTTPClient.METHOD_PATCH
	url += "?uploadType=resumable&fields=" + FILE_FIELDS.uri_encode()
	var start := await _call(parent, method, url, PackedStringArray([
			"Content-Type: application/json; charset=UTF-8",
			"X-Upload-Content-Type: application/zip",
			"X-Upload-Content-Length: %d" % bytes.size()]),
			JSON.stringify(meta).to_utf8_buffer())
	if not start.ok:
		return start
	var session := str(start.headers.get("location", ""))
	if session.is_empty():
		start.ok = false
		start.error = "Google Drive gave no upload address"
		return start
	return await _call(parent, HTTPClient.METHOD_PUT, session,
			PackedStringArray(["Content-Type: application/zip"]), bytes)
