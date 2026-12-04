extends RefCounted


## Godot's decoder keeps the last duplicate member. Check every object's keys
## structurally, including escaped spellings, before trusting a clear instruction.
## Syntax is already parsed above; quoted values are skipped as whole tokens.
static func ambiguous(body: String, unsigned_numbers := false, max_depth := 0) -> bool:
	var stack: Array = []
	var index := 0
	var previous := ""
	while index < body.length():
		var token := body[index]
		if token == '"':
			var start := index
			index += 1
			while index < body.length() and body[index] != '"':
				if body.unicode_at(index) < 32:
					return true
				index += 2 if body[index] == "\\" else 1
			index += 1
			var after := index
			while after < body.length() and body[after] in [" ", "\t", "\r", "\n"]:
				after += 1
			if after < body.length() and body[after] == ":":
				var key: Variant = JSON.parse_string(body.substr(start, index - start))
				if stack.is_empty() or not (stack.back() is Dictionary):
					return true
				if stack.back().has(key):
					return true
				stack.back()[key] = true
			previous = '"'
			continue
		if token == "{" or token == "[":
			stack.append({} if token == "{" else null)
			if max_depth > 0 and stack.size() > max_depth:
				return true
		elif token == "}" or token == "]":
			if previous == "," or stack.is_empty():
				return true
			stack.pop_back()
		if unsigned_numbers and token in ["-", "+", "."]:
			return true
		if unsigned_numbers and token >= "0" and token <= "9":
			var first_digit := index
			while index < body.length() and body[index] >= "0" and body[index] <= "9":
				index += 1
			if body[first_digit] == "0" and index - first_digit > 1:
				return true
			if index < body.length() and body[index] not in [" ", "\t", "\r", "\n", ",", "}", "]"]:
				return true
			previous = "0"
			continue
		if token not in [" ", "\t", "\r", "\n"]:
			previous = token
		index += 1
	return false
