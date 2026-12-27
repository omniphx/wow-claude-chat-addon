local ADDON, ns = ...

ns.ADDON = ADDON
ns.PROTO = 1

-- Claude's brand orange, as chat colour codes and as RGB.
ns.COLOR = "|cffd97757"
ns.RGB = { 0.85, 0.47, 0.34 }

----------------------------------------------------------------------
-- Secret values
----------------------------------------------------------------------

-- In combat and instances the client hands addons "secret" values for
-- some unit data. Comparing, concatenating or doing arithmetic on one
-- raises an error, so everything read from the game goes through Clean
-- before it is used.
local issecret = type(issecretvalue) == "function" and issecretvalue or function()
	return false
end

function ns.IsSecret(v)
	return issecret(v)
end

function ns.Clean(v)
	if issecret(v) then
		return nil
	end
	return v
end

----------------------------------------------------------------------
-- JSON (encode only)
----------------------------------------------------------------------

local ARRAY = {}

-- Marks a table as a JSON array, so an empty one encodes as [] not {}.
function ns.Array(t)
	return setmetatable(t or {}, ARRAY)
end

local ESCAPES = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function escapeChar(c)
	return ESCAPES[c] or string.format("\\u%04x", string.byte(c))
end

local function encode(v, out)
	if issecret(v) then
		out[#out + 1] = "null"
		return
	end
	local kind = type(v)
	if kind == "string" then
		-- Control characters are listed by range: %c also matches bytes above
		-- 127 in some locales, which would tear UTF-8 sequences apart.
		out[#out + 1] = '"' .. v:gsub('[%z\1-\31"\\]', escapeChar) .. '"'
	elseif kind == "number" then
		if v ~= v or v == math.huge or v == -math.huge then
			out[#out + 1] = "null"
		elseif v == math.floor(v) then
			out[#out + 1] = string.format("%.0f", v)
		else
			out[#out + 1] = string.format("%.2f", v)
		end
	elseif kind == "boolean" then
		out[#out + 1] = v and "true" or "false"
	elseif kind == "table" then
		if getmetatable(v) == ARRAY then
			out[#out + 1] = "["
			for i = 1, #v do
				if i > 1 then
					out[#out + 1] = ","
				end
				encode(v[i], out)
			end
			out[#out + 1] = "]"
		else
			-- Keys are sorted so the same data always encodes to the same
			-- text; section hashes depend on that.
			local keys = {}
			for k in pairs(v) do
				if type(k) == "string" then
					keys[#keys + 1] = k
				end
			end
			table.sort(keys)
			out[#out + 1] = "{"
			for i, k in ipairs(keys) do
				if i > 1 then
					out[#out + 1] = ","
				end
				encode(k, out)
				out[#out + 1] = ":"
				encode(v[k], out)
			end
			out[#out + 1] = "}"
		end
	else
		out[#out + 1] = "null"
	end
end

function ns.JSON(v)
	local out = {}
	encode(v, out)
	return table.concat(out)
end

----------------------------------------------------------------------
-- Bytes
----------------------------------------------------------------------

local function hexByte(c)
	return string.format("%02x", string.byte(c))
end

function ns.Hex(s)
	return (s:gsub(".", hexByte))
end

-- URL-safe base64 without padding: only letters, digits, "-" and "_", so
-- the text passes through a log file untouched.
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

function ns.Base64(s)
	local out, n = {}, 0
	local byte, floor, sub = string.byte, math.floor, string.sub
	for i = 1, #s, 3 do
		local a, b, c = byte(s, i, i + 2)
		local v = a * 65536 + (b or 0) * 256 + (c or 0)
		local i1, i2, i3, i4 = floor(v / 262144), floor(v / 4096) % 64, floor(v / 64) % 64, v % 64
		n = n + 1
		out[n] = sub(B64, i1 + 1, i1 + 1) .. sub(B64, i2 + 1, i2 + 1)
			.. (b and sub(B64, i3 + 1, i3 + 1) or "") .. (c and sub(B64, i4 + 1, i4 + 1) or "")
	end
	return table.concat(out)
end

-- Same checksum as zlib.adler32, written without the bit library.
function ns.Adler32(s)
	local a, b = 1, 0
	local byte = string.byte
	for i = 1, #s do
		a = (a + byte(s, i)) % 65521
		b = (b + a) % 65521
	end
	return b * 65536 + a
end

----------------------------------------------------------------------
-- Chat output
----------------------------------------------------------------------

-- "|" starts colour codes, textures and links in chat text. Text typed by
-- the player or written by Claude is shown literally instead.
function ns.Plain(text)
	return (tostring(text):gsub("|", "||"))
end

-- `keep` marks lines of the conversation itself, which are remembered so
-- Claude's chat window can show them again after a /reload.
function ns.Print(text, r, g, b, keep)
	r, g, b = r or 1, g or 0.86, b or 0.76
	-- Claude's own chat window if there is one; otherwise the chat tab
	-- being looked at, unless that is the combat log.
	local frame = ns.Window and ns.Window()
	if not frame then
		frame = SELECTED_CHAT_FRAME
		if not frame or frame == ChatFrame2 then
			frame = DEFAULT_CHAT_FRAME
		end
	end
	if frame and frame.AddMessage then
		frame:AddMessage(text, r, g, b)
	end
	if keep and ns.Remember then
		ns.Remember(text, r, g, b)
	end
end

-- The "[Claude]" tag that starts every line. Where the game supports
-- addon chat links it is one, like the game's own "[Party]" tag:
-- left-click opens the Claude line, right-click offers Move to New Window.
-- Chat.lua handles the clicks.
ns.LINK = "addon:ClaudeChat:tag"

function ns.Tag()
	if type(LinkUtil) == "table" and LinkUtil.IsLinkHandlerRegistered and EventRegistry
		and LinkUtil.IsLinkHandlerRegistered("addon") then
		return ns.COLOR .. "|H" .. ns.LINK .. "|h[Claude]|h|r"
	end
	return ns.COLOR .. "[Claude]|r"
end

function ns.Note(text)
	ns.Print(ns.Tag() .. " |cffaaaaaa" .. text .. "|r")
end

-- This computer's clock, not the realm's: the bridge runs on the same
-- machine and compares these timestamps with its own.
function ns.Now()
	return time()
end
