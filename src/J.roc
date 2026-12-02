import mcp.JsonValue

## Small, forgiving accessors over a dynamic JsonValue. Mattermost payloads are
## read the way the TypeScript reference reads them: a missing or mistyped
## field becomes an empty default instead of an error.
J :: [].{
	str : JsonValue, Str -> Str
	str = |v, key|
		match v.get(key) {
			Ok(String(text)) => text
			_ => ""
		}

	## Integer field. JSON numbers keep their source text, so "1751558400000"
	## parses exactly. Non-integer forms are treated as missing.
	int : JsonValue, Str -> Try(I64, [Missing])
	int = |v, key|
		match v.get(key) {
			Ok(Number(text)) => I64.from_str(text).map_err(|_| Missing)
			_ => Err(Missing)
		}

	list : JsonValue, Str -> List(JsonValue)
	list = |v, key|
		match v.get(key) {
			Ok(Array(items)) => items
			_ => []
		}

	obj : List((Str, JsonValue)) -> JsonValue
	obj = |pairs| Object(pairs)

	string : Str -> JsonValue
	string = |text| String(text)

	int_value : I64 -> JsonValue
	int_value = |num| Number(num.to_str())

	bool : Bool -> JsonValue
	bool = |flag| Bool(flag)

	encode : JsonValue -> Str
	encode = |v| v.to_str()

	parse : Str -> Try(JsonValue, [InvalidJson(Str)])
	parse = |text| JsonValue.parse(text)
}

expect J.str(J.parse("{\"a\":\"b\"}") ?? Null, "a") == "b"
expect J.str(J.parse("{\"a\":1}") ?? Null, "a") == ""
expect J.int(J.parse("{\"t\":1751558400000}") ?? Null, "t") == Ok(1751558400000)
expect J.int(J.parse("{\"t\":\"x\"}") ?? Null, "t") == Err(Missing)
expect J.encode(J.obj([("b", J.string("x\"y")), ("a", J.int_value(5))])) == "{\"b\":\"x\\\"y\",\"a\":5}"
