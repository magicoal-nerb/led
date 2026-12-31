--!strict

-- Script editor stuff that wraps the Editor stuff.
-- Has basic syntax highlighting & input handling, so yeah.
-- magicoal_nerb

local UserInputService = game:GetService("UserInputService")
local TextService = game:GetService("TextService")
local RunService = game:GetService("RunService")
local Editor = require("./Editor")

const kRepeatDelay = 0.35
const kRepeatInterval = 0.03
const kGutterWidth = 48
const kZoomStep = 2
const kMinTextSize = 8
const kMaxTextSize = 256

const Theme = {
	Background = Color3.fromRGB(30, 30, 30),
	Foreground = Color3.fromRGB(212, 212, 212),
	GutterText = Color3.fromRGB(133, 133, 133),
	Selection = Color3.fromRGB(38, 79, 120),
	Caret = Color3.fromRGB(174, 175, 173),
	Keyword = "#569CD6",
	String = "#CE9178",
	Number = "#B5CEA8",
	Comment = "#6A9955",
	ActiveLineNum = "#C6C6C6",
}

const ShiftSymbols: { [string]: string } = {
	["1"] = "!", ["2"] = "@", ["3"] = "#", ["4"] = "$", ["5"] = "%",
	["6"] = "^", ["7"] = "&", ["8"] = "*", ["9"] = "(", ["0"] = ")",
	["-"] = "_", ["="] = "+", ["["] = "{", ["]"] = "}", ["\\"] = "|",
	[";"] = ":", ["'"] = '"', [","] = "<", ["."] = ">", ["/"] = "?",
	["`"] = "~",
}

const Keywords: { [string]: boolean } = {
	["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true, ["elseif"] = true, ["end"] = true, ["false"] = true,
	["for"] = true, ["function"] = true, ["if"] = true, ["in"] = true, ["local"] = true, ["nil"] = true, ["not"] = true,
	["or"] = true, ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true, ["until"] = true, ["while"] = true,
	["print"] = true, ["workspace"] = true, ["require"] = true, ["self"] = true,
}

export type ScriptEditor = {
	src: Editor.Editor,
	textLabel: TextLabel,
	lineNumbers: TextLabel,
	caretLabel: TextLabel,
	highlightFolder: Folder,
	highlightPool: { Frame },

	boundsParams: GetTextBoundsParams,
	defaultTextSize: number,
	charWidth: number,

	dragging: boolean,
	clipboard: string,
	heldKey: Enum.KeyCode?,
	heldTime: number,
	capsLock: boolean,
	nextRepeatTime: number,

	connections: { RBXScriptConnection },
}

local ScriptEditor = {}

-- Chord helpers
local function isCtrlDown(): boolean
	return UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)
end

local function isShiftDown(): boolean
	return UserInputService:IsKeyDown(Enum.KeyCode.LeftShift)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightShift)
end

local function isAltDown(): boolean
	return UserInputService:IsKeyDown(Enum.KeyCode.LeftAlt)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightAlt)
end

-- Get a printable character from it (english rn, sorry!)
local function resolvePrintableChar(keyCode: Enum.KeyCode, shift: boolean): string?
	if keyCode == Enum.KeyCode.Space then
		return " "
	end

	if keyCode.Value < 32 or keyCode.Value > 126 then
		return nil
	end

	local str = UserInputService:GetStringForKeyCode(keyCode)
	if #str == 0 then
		str = string.char(keyCode.Value)
	end

	if shift then
		if ShiftSymbols[str] then
			return ShiftSymbols[str]
		end
		return string.upper(str)
	else
		return string.lower(str)
	end
end

local function highlight(src: string): string
	local spans: { string } = {}
	local put = function(c: string, s: string): string
		table.insert(spans, `<font color="{c}">{s}</font>`)
		return `\1{#spans}\2`
	end

	-- make it so u cant escape richtext
	src = src:gsub("[\1\2]", "")
		:gsub("&", "&amp;")
		:gsub("<", "&lt;")
		:gsub(">", "&gt;")
		:gsub('"', "&quot;")
		:gsub("'", "&apos;")

	-- string (just match quote, other stuff, followed by quot. Coulda done %b[] patterns though)
	src = src:gsub("(&quot;.-&quot;)", function(s) return if s:find("\n", 1, true) then s else put(Theme.String, s) end)
	src = src:gsub("(&apos;.-&apos;)", function(s) return if s:find("\n", 1, true) then s else put(Theme.String, s) end)

	-- comment. match is pretty simple (just match -- w/ stuff that's non newline)
	src = src:gsub("%-%-[^\n]*", function(c) return put(Theme.Comment, c) end)

	-- hex family (this one takes use of the [set] pattern in lua)
	src = src:gsub("([^\1%w_])(0[xX][%da-fA-F_]+)%f[^%w_]", function(p, n) return p .. put(Theme.Number, n) end)
	src = src:gsub("([^\1%w_])(0[bB][01_]+)%f[^%w_]", function(p, n) return p .. put(Theme.Number, n) end)

	-- decimal family (matches stuff w/ _'s aswell)
	src = src:gsub("([^\1%w_])(%d[%d_]*%.?[%d_]*)%f[^%w_]", function(p, n) return p .. put(Theme.Number, n) end)

	-- check for keywords (they are alphabetical or an underscore, followed by alphanumeric [or an underscore])
	src = src:gsub("[%a_][%w_]*", function(w) return if Keywords[w] then put(Theme.Keyword, w) else w end)
	return (src:gsub("\1(%d+)\2", function(i) return spans[tonumber(i) :: number] end))
end

-- Self explanatory
local function getCurrentLineWithNewline(self: ScriptEditor): string
	local src = self.src
	local lineStart = Editor.getStartLine(src, src.head)
	local lineEnd = Editor.getStartEnd(src, src.head)
	if lineEnd < src.totalLength then
		lineEnd += 1
	end

	return Editor.slice(src, lineStart, lineEnd)
end

function ScriptEditor.renderSelections(self: ScriptEditor, lineHeight: number)
	local rects = Editor.getSelectionRects(self.src, self.charWidth, lineHeight)
	local pool = self.highlightPool

	-- Create the visual, create a frame if needed for the pool
	for i, rect in rects do
		local frame = pool[i]
		if not frame then
			frame = Instance.new("Frame")
			frame.BorderSizePixel = 0
			frame.BackgroundColor3 = Theme.Selection
			frame.BackgroundTransparency = 0.25
			frame.ZIndex = math.max(0, self.textLabel.ZIndex - 1)
			frame.Parent = self.highlightFolder
			pool[i] = frame
		end

		frame.Position = UDim2.fromOffset(rect.x, rect.y)
		frame.Size = UDim2.fromOffset(rect.width, rect.height)
		frame.Visible = true
	end

	-- And cleanup the unused ones
	for i = #rects + 1, #pool do
		pool[i].Visible = false
	end
end

function ScriptEditor.renderLineNumbers(self: ScriptEditor)
	local src = self.src
	local currentLine = Editor.getLineOf(src, src.head)
	local totalLines = math.max(1, Editor.getLineOf(src, src.totalLength))
	local firstLine = src.canvasPosition
	local lastLine = math.min(totalLines, firstLine + src.canvasLines - 1)

	-- Go through the visible lines
	local lines = table.create(lastLine - firstLine + 1) :: { string }
	for ln = firstLine, lastLine do
		if ln == currentLine then
			table.insert(lines, `<font color="{Theme.ActiveLineNum}"><b>{ln}</b></font>`)
		else
			table.insert(lines, tostring(ln))
		end
	end

	self.lineNumbers.Text = table.concat(lines, "\n")
end

function ScriptEditor.render(self: ScriptEditor)
	-- Rerender the text and such
	local textLabel = self.textLabel
	local src = self.src
	local lineHeight = textLabel.TextSize * textLabel.LineHeight
	local caret = Editor.getCaretPosition(src, self.charWidth, lineHeight)

	textLabel.Text = highlight(Editor.getRenderText(src))
	self.caretLabel.Position = UDim2.fromOffset(caret.X, caret.Y)
	src.canvasLines = textLabel.AbsoluteSize.Y // textLabel.TextSize

	ScriptEditor.renderSelections(self, lineHeight)
	ScriptEditor.renderLineNumbers(self)
end

function ScriptEditor.setFontSize(self: ScriptEditor, newSize: number)
	-- Rerender the sizes
	local clamped = math.clamp(newSize, kMinTextSize, kMaxTextSize)
	self.textLabel.TextSize = clamped
	self.caretLabel.TextSize = clamped
	self.lineNumbers.TextSize = clamped

	self.boundsParams.Size = clamped
	self.charWidth = TextService:GetTextBoundsAsync(self.boundsParams).X / 100

	ScriptEditor.render(self)
end

function ScriptEditor.setSource(self: ScriptEditor, source: string)
	-- Sets the new source yay
	self.src = Editor.new(source)
	ScriptEditor.render(self)
end

function ScriptEditor.getSource(self: ScriptEditor): string
	-- Gets the content of what we have
	return Editor.slice(self.src, 0, self.src.totalLength)
end

-- Crusty as hell rn, handles when a key is pressed
function ScriptEditor.handleKey(self: ScriptEditor, keyCode: Enum.KeyCode, ctrl: boolean, shift: boolean, alt: boolean): boolean
	local src = self.src

	if keyCode == Enum.KeyCode.CapsLock then
		self.capsLock = not self.capsLock
	elseif ctrl then
		if keyCode == Enum.KeyCode.C then
			local sel = Editor.getSelection(src)
			self.clipboard = if #sel > 0 then sel else getCurrentLineWithNewline(self)
			return false
		elseif keyCode == Enum.KeyCode.X then
			local low, high = math.min(src.anchor, src.head), math.max(src.anchor, src.head)
			if low ~= high then
				self.clipboard = Editor.slice(src, low, high)
				Editor.replace(src, low, high, "")
			else
				self.clipboard = getCurrentLineWithNewline(self)
				Editor.deleteLine(src)
			end

			ScriptEditor.render(self)
			return true
		elseif keyCode == Enum.KeyCode.Minus then
			ScriptEditor.setFontSize(self, self.textLabel.TextSize - kZoomStep)
			return true
		elseif keyCode == Enum.KeyCode.Equals then
			ScriptEditor.setFontSize(self, self.textLabel.TextSize + kZoomStep)
			return true
		elseif keyCode == Enum.KeyCode.Zero then
			ScriptEditor.setFontSize(self, self.defaultTextSize)
			return true
		elseif keyCode == Enum.KeyCode.V then
			if #self.clipboard > 0 then
				Editor.insert(src, self.clipboard)
				ScriptEditor.render(self)
			end

			return true
		elseif keyCode == Enum.KeyCode.Z then
			if shift then
				Editor.redo(src)
			else
				Editor.undo(src)
			end

			ScriptEditor.render(self)
			return true
		elseif keyCode == Enum.KeyCode.Y then
			Editor.redo(src)
			ScriptEditor.render(self)
			return true
		elseif keyCode == Enum.KeyCode.A then
			Editor.moveTo(src, 0, false)
			Editor.moveTo(src, src.totalLength, true)
			ScriptEditor.render(self)
			return false
		elseif shift and keyCode == Enum.KeyCode.K then
			Editor.deleteLine(src)
			ScriptEditor.render(self)
			return true
		end
	end

	if keyCode == Enum.KeyCode.Backspace then
		Editor.backspace(src, ctrl)
	elseif keyCode == Enum.KeyCode.Delete then
		if src.anchor ~= src.head then
			Editor.backspace(src, false)
		elseif src.head < src.totalLength then
			Editor.moveHorizontal(src, 1, false, ctrl)
			Editor.backspace(src, ctrl)
		end
	elseif keyCode == Enum.KeyCode.Up then
		Editor.moveVertical(src, -1, shift, alt)
	elseif keyCode == Enum.KeyCode.Down then
		Editor.moveVertical(src, 1, shift, alt)
	elseif keyCode == Enum.KeyCode.Left then
		Editor.moveHorizontal(src, -1, shift, ctrl)
	elseif keyCode == Enum.KeyCode.Right then
		Editor.moveHorizontal(src, 1, shift, ctrl)
	elseif keyCode == Enum.KeyCode.Return then
		Editor.insert(src, "\n")
	elseif keyCode == Enum.KeyCode.Tab then
		Editor.insert(src, "\t")
	elseif not ctrl and not alt then
		local char = resolvePrintableChar(keyCode, shift or self.capsLock)
		if not char then
			return false
		end

		Editor.insert(src, char)
	else
		return false
	end

	ScriptEditor.render(self)
	return true
end

function ScriptEditor.heartbeat(self: ScriptEditor, dt: number)
	self.caretLabel.Visible = (os.clock() * 2.0) % 1.0 < 0.5

	local heldKey = self.heldKey
	if heldKey then
		if not UserInputService:IsKeyDown(heldKey) then
			self.heldKey = nil
			return
		end

		self.heldTime += dt
		if self.heldTime >= self.nextRepeatTime then
			self.nextRepeatTime += kRepeatInterval
			ScriptEditor.handleKey(self, heldKey, isCtrlDown(), isShiftDown(), isAltDown())
		end
	end
end

function ScriptEditor.new(textLabel: TextLabel, source: string?): ScriptEditor
	local lineNumbers = textLabel:WaitForChild("LineNumber") :: TextLabel
	local caretLabel = textLabel:WaitForChild("Caret") :: TextLabel
	textLabel.BackgroundColor3 = Theme.Background
	textLabel.TextColor3 = Theme.Foreground
	caretLabel.TextColor3 = Theme.Caret
	lineNumbers.BackgroundColor3 = Theme.Background
	lineNumbers.TextColor3 = Theme.GutterText

	local highlightFolder = Instance.new("Folder")
	highlightFolder.Name = "SelectionHighlights"
	highlightFolder.Parent = textLabel

	-- just something man
	local params = Instance.new("GetTextBoundsParams")
	params.Text = string.rep("m", 100)
	params.Width = math.huge
	params.Font = textLabel.FontFace
	params.Size = textLabel.TextSize

	local charWidth = TextService:GetTextBoundsAsync(params).X / 100

	local self: ScriptEditor = {
		src = Editor.new(source or ""),
		textLabel = textLabel,
		lineNumbers = lineNumbers,
		caretLabel = caretLabel,
		highlightFolder = highlightFolder,
		highlightPool = {},

		boundsParams = params,
		defaultTextSize = textLabel.TextSize,
		charWidth = charWidth,

		dragging = false,
		clipboard = "",
		heldKey = nil,
		heldTime = 0,
		capsLock = false,
		nextRepeatTime = 0,

		connections = {},
	}
	
	-- sorry for the crust lol
	-- lwky making your own ui system for this is a pain
	-- in the ass to do

	table.insert(self.connections, UserInputService.InputChanged:Connect(function(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseWheel then
			local src = self.src
			local maxLines = math.max(1, Editor.getLineOf(src, src.totalLength))
			src.canvasPosition = math.clamp(src.canvasPosition - input.Position.Z, 1, maxLines)
			ScriptEditor.render(self)
		elseif self.dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
			local position = Vector2.new(input.Position.X, input.Position.Y) - self.textLabel.AbsolutePosition
			local lineHeight = self.textLabel.TextSize * self.textLabel.LineHeight
			local id = Editor.getPositionFromCursor(self.src, self.charWidth, position.X, position.Y, lineHeight)

			Editor.moveTo(self.src, id, true)
			ScriptEditor.render(self)
		end
	end))

	table.insert(self.connections, UserInputService.InputEnded:Connect(function(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			self.dragging = false
		elseif input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode == self.heldKey then
			self.heldKey = nil
		end
	end))

	table.insert(self.connections, UserInputService.InputBegan:Connect(function(input: InputObject, _gameProcessed: boolean)
		if input.UserInputType == Enum.UserInputType.Keyboard then
			local repeatable = ScriptEditor.handleKey(self, input.KeyCode, isCtrlDown(), isShiftDown(), isAltDown())
			if repeatable then
				self.heldKey = input.KeyCode
				self.heldTime = 0
				self.nextRepeatTime = kRepeatDelay
			end
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 then
			self.dragging = true

			local position = Vector2.new(input.Position.X, input.Position.Y) - self.textLabel.AbsolutePosition
			local lineHeight = self.textLabel.TextSize * self.textLabel.LineHeight
			local id = Editor.getPositionFromCursor(self.src, self.charWidth, position.X, position.Y, lineHeight)
			Editor.moveTo(self.src, id, isShiftDown())

			ScriptEditor.render(self)
		end
	end))

	table.insert(self.connections, RunService.Heartbeat:Connect(function(dt: number)
		ScriptEditor.heartbeat(self, dt)
	end))

	ScriptEditor.render(self)
	return self
end

function ScriptEditor.destroy(self: ScriptEditor)
	for _, conn in self.connections do
		conn:Disconnect()
	end

	table.clear(self.connections)
	self.highlightFolder:Destroy()
end

return ScriptEditor
