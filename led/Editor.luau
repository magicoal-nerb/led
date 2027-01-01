--!strict

-- Editor, the stuff that is selected is between
-- [anchor, head]
--
-- The way that this works is through a "Gap buffer"
-- It works by essentially treating stuff within the gap as our pending
-- changes to the string, so we don't need to continually shift every single
-- time unlike a naive string insertion. The reshift occurs the same way a dynamic
-- array does basically, where it reshifts at every power of 2 (beyond kInitialGap).
--
-- So, the string is partitioned like [1 .. gapStart - 1] [gapStart .. gapEnd] [gapEnd + 1 .. length]
-- Stuff within that gap interval is not yet considered as part of the string.
-- magicoal_nerb

const kMaxHistory = 200
const kInitialGap = 512
const kNewline = 10
const kTab = 9

export type MatchResult = {
	line: number,
	start: number,
	finish: number,
	text: string,
}

export type HistoryEntry = {
	low: number,
	deleted: string,
	inserted: string,
	beforeAnchor: number,
	beforeHead: number,
	afterAnchor: number,
	afterHead: number
}

export type SelectionRect = {
	x: number,
	y: number,
	width: number,
	height: number
}

export type Editor = {
	buf: buffer,
	gapStart: number,
	gapEnd: number,
	totalLength: number,

	canvasPosition: number,
	canvasLines: number,
	tabSize: number,

	anchor: number,
	head: number,
	goalCol: number?,

	undoStack: { HistoryEntry },
	redoStack: { HistoryEntry },
	lastEditKind: ("insert" | "delete" | "other")?
}

local Editor = {}

local function isalnum(a: number): boolean
	return (a >= string.byte('0') and a <= string.byte('9'))
		or (a >= string.byte('A') and a <= string.byte('Z'))
		or (a >= string.byte('a') and a <= string.byte('z'))
		or a == string.byte('_')
end

local function isspace(a: number): boolean
	return a == string.byte(' ')
		or a == string.byte('\t')
		or a == string.byte('\r')
		or a == string.byte('\v')
end

local function getVisualColumn(self: Editor, lineStart: number, pos: number): number
	local col = 0
	local tabSize = self.tabSize
	for p = lineStart, pos - 1 do
		-- thanks tabs
		if Editor.byteAt(self, p) == kTab then
			col += tabSize - (col % tabSize)
		else
			col += 1
		end
	end

	return col
end

local function getOffsetFromVisualCol(self: Editor, lineStart: number, lineEnd: number, targetCol: number): number
	local col = 0
	local tabSize = self.tabSize
	for p = lineStart, lineEnd - 1 do
		-- also, thanks tabs...
		local advance = if Editor.byteAt(self, p) == kTab
			then (tabSize - (col % tabSize))
			else 1

		if targetCol < col + (advance * 0.5) then
			return p
		end

		col += advance
	end

	return lineEnd
end

local function isneither(a: number): boolean
	return not isalnum(a) and not isspace(a)
end

local function classify(what: number): (a: number) -> boolean
	if isalnum(what) then
		return isalnum
	elseif isspace(what) then
		return isspace
	else
		return isneither
	end
end

local function moveGap(self: Editor, pos: number)
	if pos == self.gapStart then
		return
	end

	local gapLen = self.gapEnd - self.gapStart
	if pos < self.gapStart then
		-- We're editing to the left of our selection/gap
		-- AAABBBBBBBBBBBBB
		-- ^  [start   end]

		local count = self.gapStart - pos
		buffer.copy(self.buf, self.gapEnd - count, self.buf, pos, count)
	else
		-- We're editing to the right of our selection/gap
		-- BBBBBBBBBBBBBAAAA
		-- [start   end] ^

		local count = pos - self.gapStart
		buffer.copy(self.buf, self.gapStart, self.buf, self.gapEnd, count)
	end

	self.gapStart = pos
	self.gapEnd = pos + gapLen
end

local function ensureGap(self: Editor, needed: number)
	local gapLen = self.gapEnd - self.gapStart
	if gapLen >= needed then
		-- No need for reallocation
		return
	end

	-- Okay so reallocate then w/ 2x growth factor
	local oldCap = buffer.len(self.buf)
	local newCap = math.max(oldCap * 2, oldCap + needed + kInitialGap)
	local newBuf = buffer.create(newCap)
	local afterCount = oldCap - self.gapEnd

	if self.gapStart > 0 then
		buffer.copy(newBuf, 0, self.buf, 0, self.gapStart)
	end

	if afterCount > 0 then
		buffer.copy(newBuf, newCap - afterCount, self.buf, self.gapEnd, afterCount)
	end

	self.buf = newBuf
	self.gapEnd = newCap - afterCount
end

local function pushUndoEntry(self: Editor, entry: HistoryEntry)
	table.insert(self.undoStack, entry)
	if #self.undoStack > kMaxHistory then
		-- Alright then dequeue
		table.remove(self.undoStack, 1)
	end

	table.clear(self.redoStack)
end

local function stepWord(self: Editor, head: number, dir: number): number
	local limit = math.max(dir, 0) * self.totalLength
	local look = math.min(dir, 0)

	-- Skip whitespace
	while head ~= limit and isspace(Editor.byteAt(self, head + look)) do
		head += dir
	end

	local first = Editor.byteAt(self, head + look)
	if first == kNewline then
		return head + dir
	end

	-- Kay then match the similar stuff together
	local match = classify(first)
	while head ~= limit do
		local b = Editor.byteAt(self, head + look)
		if b == kNewline or not match(b) then
			break
		end
		head += dir
	end

	return head
end

function Editor.new(data: string): Editor
	-- Just incase lol
	data = string.gsub(data, "\r\n", "\n")

	local len = #data
	local capacity = len + kInitialGap
	local buf = buffer.create(capacity)
	if len > 0 then
		-- Buffers my beloved :3
		buffer.writestring(buf, 0, data, len)
	end

	return {
		buf = buf,
		gapStart = len,
		gapEnd = capacity,
		totalLength = len,

		canvasPosition = 1,
		canvasLines = 30,
		tabSize = 4,

		anchor = 0,
		head = 0,
		goalCol = nil,

		undoStack = {},
		redoStack = {},
		lastEditKind = nil,
	}
end

-- Replace [low, high] with text. Only really used for undo/redo stuff.
-- Can also use later for find replace
local function applyRawReplace(self: Editor, low: number, high: number, text: string)
	-- Capture the stuff from [low, high]
	moveGap(self, low)
	self.gapEnd += (high - low)

	local textLen = #text
	if textLen > 0 then
		-- Then we replace the subsequenct stuff with our text
		ensureGap(self, textLen)
		buffer.writestring(self.buf, self.gapStart, text, textLen)
		self.gapStart += textLen
	end

	-- Check the difference when we replaced that
	self.totalLength += textLen - (high - low)

	local caret = low + textLen
	self.anchor = caret
	self.head = caret
	self.goalCol = nil

	Editor.updateCanvasPosition(self)
end

local function applyReplace(self: Editor, low: number, high: number, text: string, coalesce: boolean?)
	local beforeAnchor = self.anchor
	local beforeHead = self.head
	local deleted = if high > low then Editor.slice(self, low, high) else ""

	-- Alright then just replace [low, high] with text
	applyRawReplace(self, low, high, text)

	if coalesce and #self.undoStack > 0 then
		-- Add onto whatever we have currently
		-- in the undo stack (we merge replace operations contiguous to eachother)
		local top = self.undoStack[#self.undoStack]
		if top.low + #top.inserted == low and #deleted == 0 then
			top.inserted ..= text
			top.afterAnchor = self.anchor
			top.afterHead = self.head
			table.clear(self.redoStack)
			return
		end
	end

	pushUndoEntry(self, {
		low = low,
		deleted = deleted,
		inserted = text,
		beforeAnchor = beforeAnchor,
		beforeHead = beforeHead,
		afterAnchor = self.anchor,
		afterHead = self.head,
	})
end

-- Gets the line content
local function getLine(self: Editor, line: number): string
	local start = Editor.getLineStart(self, line)
	local finish = Editor.getStartEnd(self, start)
	return Editor.slice(self, start, finish)
end

-- Writes the line content
local function writeLine(self: Editor, line: number, text: string)
	local start = Editor.getLineStart(self, line)
	local finish = Editor.getStartEnd(self, start)
	applyRawReplace(self, start, finish, text)
end

function Editor.undo(self: Editor): boolean
	local entry = table.remove(self.undoStack)
	if not entry then
		-- Nothing to undo...
		return false
	end

	-- Alright run it back
	applyRawReplace(self, entry.low, entry.low + #entry.inserted, entry.deleted)
	self.anchor = entry.beforeAnchor
	self.head = entry.beforeHead
	self.goalCol = nil
	self.lastEditKind = nil
	Editor.updateCanvasPosition(self)

	table.insert(self.redoStack, entry)
	return true
end

function Editor.redo(self: Editor): boolean
	local entry = table.remove(self.redoStack)
	if not entry then
		-- Nothing to redo...
		return false
	end

	-- Alright run it back
	applyRawReplace(self, entry.low, entry.low + #entry.deleted, entry.inserted)
	self.anchor = entry.afterAnchor
	self.head = entry.afterHead
	self.goalCol = nil
	self.lastEditKind = nil
	Editor.updateCanvasPosition(self)

	table.insert(self.undoStack, entry)
	return true
end

-- Equivalent of string.byte(str, pos)
function Editor.byteAt(self: Editor, pos: number): number
	if pos < 0 or pos >= self.totalLength then
		return 0
	end

	-- Before the gap began so it's just
	-- the normal stuff. After it, we have to
	-- make sure to skip over it
	local idx = if pos < self.gapStart
		then pos
		else pos + (self.gapEnd - self.gapStart)
	return buffer.readu8(self.buf, idx)
end

-- Equivalent of str[low..high]
function Editor.slice(self: Editor, low: number, high: number): string
	low = math.max(0, low)
	high = math.min(self.totalLength, high)
	if low >= high then
		return ""
	end

	local gapLen = self.gapEnd - self.gapStart
	if high <= self.gapStart then
		-- Case where we have [low, high]  [gap]
		return buffer.readstring(self.buf, low, high - low)
	elseif low >= self.gapStart then
		-- Case where we have [gap] [low, high]
		return buffer.readstring(self.buf, low + gapLen, high - low)
	else
		-- Case where we have [low gap high]
		local left = buffer.readstring(self.buf, low, self.gapStart - low)
		local right = buffer.readstring(self.buf, self.gapEnd, high - self.gapStart)
		return left .. right
	end
end

-- Gets the byte where the line starts
function Editor.getLineStart(self: Editor, line: number): number
	if line <= 1 then
		-- Bud you're not getting anything
		return 0
	end

	local targetBreaks = line - 1
	local seenBreaks = 0
	local buf = self.buf
	local gapStart = self.gapStart
	local gapEnd = self.gapEnd
	local gapLen = gapEnd - gapStart
	local bufLen = buffer.len(buf)

	-- Check till gap start
	for i = 0, gapStart - 1 do
		if buffer.readu8(buf, i) == kNewline then
			seenBreaks += 1
			if seenBreaks == targetBreaks then
				return i + 1
			end
		end
	end

	-- Kay then we check the rest after gap end
	for i = gapEnd, bufLen - 1 do
		if buffer.readu8(buf, i) == kNewline then
			seenBreaks += 1
			if seenBreaks == targetBreaks then
				return (i - gapLen) + 1
			end
		end
	end

	return self.totalLength
end

-- Same thing w/ getLineStart but the inverse, we check until we hit goal.
function Editor.getLineOf(self: Editor, goal: number): number
	local clamped = math.clamp(goal, 0, self.totalLength)
	local line = 1
	local buf = self.buf
	local gapStart = self.gapStart
	local gapEnd = self.gapEnd
	local gapLen = gapEnd - gapStart

	-- Check till gap start
	local leftEnd = math.min(clamped, gapStart)
	for i = 0, leftEnd - 1 do
		if buffer.readu8(buf, i) == kNewline then
			line += 1
		end
	end

	if clamped <= gapStart then
		return line
	end

	-- Kay then we check the rest after gap end
	local rightEnd = clamped + gapLen
	for i = gapEnd, rightEnd - 1 do
		if buffer.readu8(buf, i) == kNewline then
			line += 1
		end
	end

	return line
end

-- Gets where the line begins from cursor
function Editor.getStartLine(self: Editor, cursor: number): number
	local pos = math.clamp(cursor, 0, self.totalLength) - 1
	local buf = self.buf
	local gapStart = self.gapStart
	local gapLen = self.gapEnd - gapStart

	while pos >= gapStart do
		if buffer.readu8(buf, pos + gapLen) == kNewline then
			return pos + 1
		end
		pos -= 1
	end

	while pos >= 0 do
		if buffer.readu8(buf, pos) == kNewline then
			return pos + 1
		end
		pos -= 1
	end

	return 0
end

-- Gets where the line ends from cursor
function Editor.getStartEnd(self: Editor, cursor: number): number
	local pos = math.max(0, cursor)
	local total = self.totalLength
	local buf = self.buf
	local gapStart = self.gapStart
	local gapLen = self.gapEnd - gapStart

	while pos < gapStart and pos < total do
		if buffer.readu8(buf, pos) == kNewline then
			return pos
		end

		pos += 1
	end

	while pos < total do
		if buffer.readu8(buf, pos + gapLen) == kNewline then
			return pos
		end

		pos += 1
	end

	return total
end

-- Gets the stuff currently selected from [anchor, head]
function Editor.getSelectionRects(self: Editor, charWidth: number, lineHeight: number): { SelectionRect }
	local low, high = math.min(self.anchor, self.head), math.max(self.anchor, self.head)
	if low == high then
		-- Alright so nothing
		return {}
	end

	local rects: { SelectionRect } = {}
	local firstVisibleLine = self.canvasPosition
	local lastVisibleLine = self.canvasPosition + self.canvasLines - 1

	local selStartLine = Editor.getLineOf(self, low)
	local selEndLine = Editor.getLineOf(self, high)

	local startLine = math.max(selStartLine, firstVisibleLine)
	local endLine = math.min(selEndLine, lastVisibleLine)

	for line = startLine, endLine do
		local lineStart = Editor.getLineStart(self, line)
		if lineStart > self.totalLength then
			break
		end

		local lineEnd = Editor.getStartEnd(self, lineStart)
		local segStart = math.max(low, lineStart)
		local segEnd = math.min(high, lineEnd)

		local startCol = getVisualColumn(self, lineStart, segStart)
		local endCol = getVisualColumn(self, lineStart, segEnd)

		local x = startCol * charWidth
		local width = (endCol - startCol) * charWidth

		if high > lineEnd then
			-- To add a little newline character to be highlighted
			width += charWidth
		end

		if width <= 0 then
			continue
		end

		-- We have a legit rect width yay :D
		table.insert(rects, {
			x = x,
			y = (line - firstVisibleLine) * lineHeight,
			width = width,
			height = lineHeight,
		})
	end

	return rects
end

-- Update the current vertical scroll
function Editor.updateCanvasPosition(self: Editor)
	local high = Editor.getLineOf(self, math.max(self.anchor, self.head))
	local low = Editor.getLineOf(self, math.min(self.anchor, self.head))

	local position = math.min(self.canvasPosition, low)
	local bottom = self.canvasPosition + self.canvasLines - 1
	if high > bottom then
		position += high - bottom
	end

	self.canvasPosition = math.max(1, position)
end

-- Gets what the editor can currently see
function Editor.getRenderText(self: Editor): string
	local position = self.canvasPosition
	local start, finish = Editor.getLineStart(self, position), Editor.getLineStart(self, position + self.canvasLines)
	local raw = Editor.slice(self, start, finish)

	local out = table.create(#raw) :: { string }
	local col = 0
	local tabSize = self.tabSize
	for i = 1, #raw do
		local b = string.byte(raw, i)
		if b == kNewline then
			col = 0
			table.insert(out, "\n")
		elseif b == kTab then
			local spaces = tabSize - (col % tabSize)
			col += spaces
			table.insert(out, string.rep(" ", spaces))
		else
			col += 1
			table.insert(out, string.sub(raw, i, i))
		end
	end

	return table.concat(out)
end

-- Replaces str[low..high] = text
function Editor.replace(self: Editor, low: number, high: number, text: string)
	self.lastEditKind = "other"
	applyReplace(self, low, high, text, false)
end

-- Gets the current selection str[head..anchor]
function Editor.getSelection(self: Editor): string
	return Editor.slice(self, math.min(self.head, self.anchor), math.max(self.head, self.anchor))
end

-- Its the thing where you do alt + up/down
function Editor.moveSwap(self: Editor, dir: number)
	local origAnchor, origHead = self.anchor, self.head
	local low, high = math.min(self.anchor, self.head), math.max(self.anchor, self.head)
	if high > low and Editor.byteAt(self, high - 1) == kNewline then
		high -= 1
	end

	local start, finish = Editor.getStartLine(self, low), Editor.getStartEnd(self, high)
	if dir == -1 then
		-- We goin down
		if start == 0 then
			return
		end

		self.lastEditKind = "other"
		local previousStart = Editor.getStartLine(self, start - 1)
		local above = Editor.slice(self, previousStart, start - 1)
		local block = Editor.slice(self, start, finish)
		applyReplace(self, previousStart, finish, `{block}\n{above}`, false)

		local delta = previousStart - start
		self.anchor = origAnchor + delta
		self.head = origHead + delta
	else
		-- We goin up
		if finish >= self.totalLength then
			return
		end

		self.lastEditKind = "other"
		local nextStart = finish + 1
		local nextFinish = Editor.getStartEnd(self, nextStart)
		local block = Editor.slice(self, start, finish)
		local below = Editor.slice(self, nextStart, nextFinish)

		applyReplace(self, start, nextFinish, `{below}\n{block}`, false)
		local delta = #below + 1
		self.anchor = origAnchor + delta
		self.head = origHead + delta
	end

	-- See if we can merge
	local top = self.undoStack[#self.undoStack]
	if top then
		top.beforeAnchor = origAnchor
		top.beforeHead = origHead
		top.afterAnchor = self.anchor
		top.afterHead = self.head
	end

	self.goalCol = nil
	Editor.updateCanvasPosition(self)
end

-- Gets where the line where we're editing is located
function Editor.getCaretPosition(self: Editor, charWidth: number, lineHeight: number): Vector2
	local lastNewline = 0
	local y = 0
	local buf = self.buf
	local gapStart = self.gapStart
	local gapEnd = self.gapEnd
	local gapLen = gapEnd - gapStart
	local head = self.head

	local leftEnd = math.min(head, gapStart)
	for i = 0, leftEnd - 1 do
		if buffer.readu8(buf, i) == kNewline then
			y += 1
			lastNewline = i + 1
		end
	end

	if head > gapStart then
		-- Make sure to read current stuff
		local rightEnd = head + gapLen
		for i = gapEnd, rightEnd - 1 do
			if buffer.readu8(buf, i) == kNewline then
				y += 1
				lastNewline = (i - gapLen) + 1
			end
		end
	end

	local visualCol = getVisualColumn(self, lastNewline, head)
	y -= self.canvasPosition - 1

	return Vector2.new(visualCol * charWidth, y * lineHeight)
end

-- Done through clicking
function Editor.getPositionFromCursor(self: Editor, charWidth: number, x: number, y: number, lineHeight: number): number
	local lines = math.max(1, math.floor(y / lineHeight) + self.canvasPosition)

	local cursor = Editor.getLineStart(self, lines)
	local finish = Editor.getStartEnd(self, cursor)
	if finish == cursor or x <= 0 then
		return cursor
	end

	return getOffsetFromVisualCol(self, cursor, finish, x / charWidth)
end

-- Done through dragging
function Editor.moveTo(self: Editor, position: number, shift: boolean)
	self.head = math.clamp(position, 0, self.totalLength)
	if not shift then
		self.anchor = self.head
	end

	self.goalCol = nil
	self.lastEditKind = nil
	Editor.updateCanvasPosition(self)
end

-- left/right arrows
function Editor.moveHorizontal(self: Editor, dir: number, shift: boolean, ctrl: boolean)
	self.head = if ctrl
		then stepWord(self, self.head, dir)
		else math.clamp(self.head + dir, 0, self.totalLength)

	if not shift then
		-- If we're not holding shift then
		-- the selection region should be a single point
		self.anchor = self.head
	end

	self.goalCol = getVisualColumn(self, Editor.getStartLine(self, self.head), self.head)
	self.lastEditKind = nil
	Editor.updateCanvasPosition(self)
end

-- up/down arrows
function Editor.moveVertical(self: Editor, dir: number, shift: boolean, alt: boolean)
	if alt then
		return Editor.moveSwap(self, dir)
	end

	local currentLine = Editor.getStartLine(self, self.head)
	local currentCol = self.goalCol or getVisualColumn(self, currentLine, self.head)

	if dir == -1 then
		-- We goin down
		if currentLine == 0 then
			return
		end

		self.head = getOffsetFromVisualCol(self, Editor.getStartLine(self, currentLine - 1), currentLine - 1, currentCol)
	else
		-- We goin up
		local lineEnd = Editor.getStartEnd(self, self.head)
		if lineEnd >= self.totalLength then
			return
		end

		local nextLine = lineEnd + 1
		self.head = getOffsetFromVisualCol(self, nextLine, Editor.getStartEnd(self, nextLine), currentCol)
	end

	if not shift then
		-- If we're not holding shift then
		-- the selection region should be a single point
		self.anchor = self.head
	end

	self.lastEditKind = nil
	self.goalCol = currentCol
	Editor.updateCanvasPosition(self)
end

function Editor.insert(self: Editor, what: string)
	local low, high = math.min(self.anchor, self.head), math.max(self.anchor, self.head)

	local isSingleChar = (low == high) and (#what == 1)
	local breaksWord = isSingleChar and (what == " " or what == "\n" or what == "\t")
	local coalesce = isSingleChar and not breaksWord and self.lastEditKind == "insert"

	-- We only apply stuff in the undo stack once it turns into a proper word
	-- rather than doing it per character (that's the point of checking whitespace for breaking words
	-- and coalescing is grouping up insertions together.)
	self.lastEditKind = if isSingleChar and not breaksWord then "insert" else "other"
	applyReplace(self, low, high, what, coalesce)
end

function Editor.backspace(self: Editor, ctrl: boolean)
	local low, high = math.min(self.anchor, self.head), math.max(self.anchor, self.head)
	if low == high then
		low -= 1
		if low < 0 then
			return
		end

		if ctrl then
			-- Skip useless whitespace...
			while low >= 0 and isspace(Editor.byteAt(self, low)) do
				low -= 1
			end

			-- Delete matching stuff...
			local match = classify(Editor.byteAt(self, low))
			while low >= 0 do
				if not match(Editor.byteAt(self, low)) then
					break
				else
					low -= 1
				end
			end

			low += 1
		end
	end

	self.lastEditKind = "delete"
	applyReplace(self, math.max(low, 0), high, "", false)
end

-- Matches stuff w/ a pattern. Most useful for Regex finding, extracting stuff for an LSP (i might add a basic one soon lol)
function Editor.match(self: Editor, pattern: string, caseSensitive: boolean?): { MatchResult }
	local results: { MatchResult } = {}
	if #pattern == 0 or self.totalLength == 0 then
		-- Well it's empty so nothing lol
		return results
	end

	local full = Editor.slice(self, 0, self.totalLength)
	local hay = if caseSensitive == false then string.lower(full) else full
	local needle = if caseSensitive == false then string.lower(pattern) else pattern

	local line = 1
	local lastScanPos = 1
	local searchPos = 1

	while searchPos <= #hay do
		local ok, start, finish = pcall(string.find, hay, needle, searchPos, false)
		if not ok or not start or not finish then
			-- Couldnt find anything!
			break
		end

		-- Guard against zero-length patterns (like "a*" or "^") to avoid infinite loops
		if finish < start then
			searchPos = start + 1
			continue
		end

		-- Incrementally count newlines between the previous match and this match in O(n) total
		for i = lastScanPos, start - 1 do
			if string.byte(full, i) == kNewline then
				line += 1
			end
		end
		
		-- Cool, we found a match!
		lastScanPos = start
		table.insert(results, {
			line = line,
			start = start - 1,
			finish = finish,
			text = string.sub(full, start, finish),
		})

		searchPos = finish + 1
	end

	return results
end

function Editor.comment(self: Editor)
	local origAnchor, origHead = self.anchor, self.head
	local low, high = math.min(origAnchor, origHead), math.max(origAnchor, origHead)

	local effectiveHigh = if high > low and Editor.byteAt(self, high - 1) == kNewline then high - 1 else high
	local firstLine = Editor.getLineOf(self, low)
	local lastLine = Editor.getLineOf(self, effectiveHigh)

	local blockStart = Editor.getLineStart(self, firstLine)
	local blockEnd = Editor.getStartEnd(self, effectiveHigh)
	local beforeBlock = Editor.slice(self, blockStart, blockEnd)
	
	local allCommented = true
	local hasNonEmpty = false
	local minIndent = math.huge

	-- Make sure everything there was all commented in order
	-- to uncomment everything
	for ln = firstLine, lastLine do
		-- Skip whitespace at the beginning...
		local line = getLine(self, ln)
		local indent, rest = string.match(line, "^([ \t]*)(.*)$")
		if not rest or #rest <= 0 then
			continue
		end
		
		hasNonEmpty = true
		minIndent = math.min(minIndent, #(indent :: string))
		
		if string.sub(rest, 1, 2) ~= "--" then
			-- Welp, that's a shame
			allCommented = false
		end
	end

	if not hasNonEmpty then
		-- Alright then we just comment first line
		minIndent = 0
		allCommented = false
	end

	local anchor, head = origAnchor, origHead
	for ln = firstLine, lastLine do
		local lineStart = Editor.getLineStart(self, ln)
		local line = getLine(self, ln)
		local delta = 0

		if allCommented then
			-- We'll uncomment by removing the --
			local prefix, after = string.match(line, "^([ \t]*)%-%- ?(.*)$")
			if prefix and after then
				local updated = prefix .. after
				writeLine(self, ln, updated)
				delta = #updated - #line
			end
		elseif not hasNonEmpty or string.match(line, "[^ \t]") then
			-- We'll comment by doing the --
			local pos = math.min(#line, minIndent :: number)
			local updated = string.sub(line, 1, pos) .. "-- " .. string.sub(line, pos + 1)
			writeLine(self, ln, updated)
			delta = 3
		end

		if delta ~= 0 then
			if anchor >= lineStart then
				anchor = math.max(lineStart, anchor + delta)
			end
			if head >= lineStart then
				head = math.max(lineStart, head + delta)
			end
		end
	end
	
	local afterBlock = Editor.slice(self, blockStart, Editor.getStartEnd(self, Editor.getLineStart(self, lastLine)))
	if beforeBlock == afterBlock then
		-- So nothing happened
		return
	end

	self.anchor = anchor
	self.head = head
	self.lastEditKind = "other"

	pushUndoEntry(self, {
		low = blockStart,
		deleted = beforeBlock,
		inserted = afterBlock,
		beforeAnchor = origAnchor,
		beforeHead = origHead,
		afterAnchor = anchor,
		afterHead = head,
	})
end

-- Gets the bounds of the current word (same idea behind the ctrl+left/right)
function Editor.getWordBounds(self: Editor, pos: number): (number, number)
	if self.totalLength == 0 then
		-- It's empty lol
		return 0, 0
	end

	local idx = math.clamp(pos, 0, self.totalLength - 1)
	local b = Editor.byteAt(self, idx)
	if b == kNewline then
		-- Just only select the newline stuff
		return idx, idx + 1
	end

	local match = classify(b)
	local low = idx
	while low > 0 do
		-- Kay expand leftwards
		local prev = Editor.byteAt(self, low - 1)
		if prev == kNewline or not match(prev) then
			break
		end
		
		low -= 1
	end

	local high = idx + 1
	while high < self.totalLength do
		-- Kay expand rightwards
		local nextByte = Editor.byteAt(self, high)
		if nextByte == kNewline or not match(nextByte) then
			break
		end
		
		high += 1
	end

	-- Thats it
	return low, high
end

-- For the awesome tab pressing stuff
function Editor.tab(self: Editor, shift: boolean)
	local origAnchor, origHead = self.anchor, self.head
	local low, high = math.min(origAnchor, origHead), math.max(origAnchor, origHead)

	if low == high and not shift then
		-- Alright just insert a normal tab
		Editor.insert(self, "\t")
		return
	end

	-- Don't include next line if we're selecting a newline character
	local effectiveHigh = if high > low and Editor.byteAt(self, high - 1) == kNewline then high - 1 else high
	local firstLine = Editor.getLineOf(self, low)
	local lastLine = Editor.getLineOf(self, effectiveHigh)

	local blockStart = Editor.getLineStart(self, firstLine)
	local blockEnd = Editor.getStartEnd(self, effectiveHigh)
	local beforeBlock = Editor.slice(self, blockStart, blockEnd)

	local anchor, head = origAnchor, origHead

	for ln = firstLine, lastLine do
		local lineStart = Editor.getLineStart(self, ln)
		local line = getLine(self, ln)
		local delta = 0

		if shift then
			if string.byte(line, 1) == kTab then
				-- Case 1: we just add a tab
				writeLine(self, ln, string.sub(line, 2))
				delta = -1
			elseif string.byte(line, 1) == string.byte(" ") then
				-- Case 2: or spaces if needed
				local spaces = 0
				while spaces < self.tabSize and string.byte(line, spaces + 1) == string.byte(" ") do
					spaces += 1
				end
				writeLine(self, ln, string.sub(line, spaces + 1))
				delta = -spaces
			end
		else
			-- Otherwise we just add a tab to that line
			writeLine(self, ln, "\t" .. line)
			delta = 1
		end

		if delta == 0 then
			continue
		end
		
		-- Update anchor and head positions to be accurate lol
		if anchor > lineStart then
			anchor = math.max(lineStart, anchor + delta)
		end
		
		if head > lineStart then
			head = math.max(lineStart, head + delta)
		end
	end

	local afterBlock = Editor.slice(self, blockStart, Editor.getStartEnd(self, Editor.getLineStart(self, lastLine)))
	if beforeBlock == afterBlock then
		-- So nothing happened
		return
	end

	self.anchor = anchor
	self.head = head
	self.lastEditKind = "other"

	pushUndoEntry(self, {
		low = blockStart,
		deleted = beforeBlock,
		inserted = afterBlock,
		beforeAnchor = origAnchor,
		beforeHead = origHead,
		afterAnchor = anchor,
		afterHead = head,
	})
end

-- Jumps the caret to the start (or first non-whitespace char) of a line
function Editor.gotoLine(self: Editor, line: number, col: number?)
	local targetLine = math.max(1, math.floor(line))
	local start = Editor.getLineStart(self, targetLine)
	local finish = Editor.getStartEnd(self, start)
	
	-- Go within this lol
	local pos = math.clamp(start + (col or 0), start, finish)
	Editor.moveTo(self, pos, false)
end

-- Delete the current line lol
function Editor.deleteLine(self: Editor)
	local low, high = math.min(self.anchor, self.head), math.max(self.anchor, self.head)
	if low == high then
		-- For some reason doing this compounded causes a type error..?
		low = Editor.getStartLine(self, self.head)
		high = Editor.getStartEnd(self, self.head)

		if high < self.totalLength and Editor.byteAt(self, high) == kNewline then
			-- We ended up on a newline so delete that too
			high += 1
		elseif low > 0 and Editor.byteAt(self, low - 1) == kNewline then
			-- Lower end ended up on a newline so delete that too
			low -= 1
		end
	end

	self.lastEditKind = "delete"
	applyReplace(self, low, high, "", false)

	self.anchor = low
	self.head = low
end

return Editor
