-- A small task board: ordinary Lua 5.4, written for the syntax corpus.
-- It uses tables, metatables, closures, varargs, both comment styles and
-- strings in several forms.

local M = {}

M.VERSION = "1.7.0"
M.MAX_TASKS = 1_024
M.MASK = 0xdeadbeef
M.BITS = 0b1010_1010
M.OCTAL = 0755

local Priority = {
    LOW = 0,
    NORMAL = 1,
    HIGH = 2,
}

local labels = { "core", "docs", "build" }

--- A task with an optional owner.
local Task = {}
Task.__index = Task

function Task.new(id, title, priority)
    local self = setmetatable({}, Task)
    self.id = id
    self.title = title or "untitled"
    self.priority = priority or Priority.NORMAL
    self.done = false
    self.owner = nil
    return self
end

function Task:isOpen()
    return not self.done
end

function Task:describe()
    return string.format("#%d %s (%s)", self.id, self.title, self:label())
end

function Task:label()
    if self.priority >= Priority.HIGH then
        return "high"
    elseif self.priority == Priority.LOW then
        return "low"
    else
        return "normal"
    end
end

--- A board keeps tasks in insertion order.
local Board = {}
Board.__index = Board

function Board.new()
    return setmetatable({ tasks = {}, next_id = 1 }, Board)
end

function Board:add(title, priority)
    if #self.tasks >= M.MAX_TASKS then
        error("board is full", 2)
    end
    local id = self.next_id
    self.next_id = self.next_id + 1
    table.insert(self.tasks, Task.new(id, title, priority))
    return id
end

function Board:openCount()
    local n = 0
    for _, task in ipairs(self.tasks) do
        if task:isOpen() then
            n = n + 1
        end
    end
    return n
end

local function parsePriority(text)
    local lower = string.lower(text)
    if lower == "low" then
        return Priority.LOW
    elseif lower == "high" then
        return Priority.HIGH
    end
    return nil
end

local function map(tbl, fn, ...)
    local out = {}
    for i = 1, #tbl do
        out[i] = fn(tbl[i], ...)
    end
    return out
end

--[[ A long comment: it can span lines and hold "quotes" and
     a \ backslash without ending early. ]]

local board = Board.new()
local urgent = board.add("fix the \"urgent\" bug\n", Priority.HIGH)
board.add("write docs\twith tabs", Priority.LOW)
board.add([==[ship it: a long string with "quotes" and 'more']==], Priority.NORMAL)

local raw = [[a long string keeps
its lines]]
local count = 3 + 4 * 5 - 2 ^ 3
local ratio = 1.5e-3
local letter = 'x'

print(string.format("v%s open=%d count=%d ratio=%g letter=%s mask=%x bits=%d oct=%d",
    M.VERSION, board:openCount(), count, ratio, letter, M.MASK, M.BITS, M.OCTAL))
print(raw)

local names = map(labels, string.upper)
for index, name in ipairs(names) do
    if index == 2 then
        goto continue
    end
    print(index, name, board.tasks[index].title)
    ::continue::
end

local n = 0
while n < 2 do
    n = n + 1
end
repeat
    n = n - 1
until n <= 0

local function summarise(...)
    local first, rest = ...
    return first, select("#", ...)
end

local ok, err = pcall(function()
    local task = board.tasks[urgent]
    task.owner = "ada"
    print(task:describe())
    return parsePriority("HIGH")
end)

if not ok then
    print("board error: " .. tostring(err))
end
print(summarise("done", 2, 3))
