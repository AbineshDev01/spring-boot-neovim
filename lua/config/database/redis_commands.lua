-- Redis commands as text: words with redis-cli's quoting, and what a command does.

local M = {}

local ESCAPES = { n = "\n", r = "\r", t = "\t", b = "\b", a = "\a" }
local ESCAPED = { ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t", ["\b"] = "\\b", ["\a"] = "\\a", ['"'] = '\\"', ["\\"] = "\\\\" }

--- Whether `value` can be shown as it is: UTF-8 without control characters.
function M.is_text(value)
  if value:find("[%z\1-\8\11\12\14-\31\127]") then
    return false
  elseif not value:find("[\128-\255]") then
    return true
  end
  local rest = value
    :gsub("[\240-\244][\128-\191][\128-\191][\128-\191]", " ")
    :gsub("[\224-\239][\128-\191][\128-\191]", " ")
    :gsub("[\194-\223][\128-\191]", " ")
  return not rest:find("[\128-\255]")
end

--- `value` in quotes, the way redis-cli shows and reads it.
function M.quoted(value)
  local text = value:gsub('[%c"\\]', function(char)
    return ESCAPED[char] or ("\\x%02x"):format(char:byte())
  end)
  if not M.is_text(value) then
    text = text:gsub("[\128-\255]", function(char)
      return ("\\x%02x"):format(char:byte())
    end)
  end
  return '"' .. text .. '"'
end

--- A command as it is typed into redis-cli.
function M.shown(command)
  return table.concat(
    vim.tbl_map(function(word)
      word = tostring(word)
      return word:find("^[^%s%c\"'\\#\128-\255][^%s%c\"'\\\128-\255]*$") and word or M.quoted(word)
    end, command),
    " "
  )
end

--- `text` for a pattern that matches only it.
function M.escape_pattern(text)
  return (text:gsub("[*?%[%]\\]", "\\%0"))
end

--- The words of a command: { value, from, to } each; nil and { message, offset }.
function M.words(text)
  local words, at = {}, 1
  while true do
    at = text:find("%S", at)
    if not at then
      return words
    end
    local from, parts = at, {}
    while at <= #text and not text:find("^%s", at) do
      local quote = text:match("^[\"']", at)
      if quote then
        local open = at
        at = at + 1
        while text:sub(at, at) ~= quote do
          local char = text:sub(at, at)
          if char == "" then
            return nil, { message = "This quote is not closed", offset = open }
          elseif char == "\\" and quote == '"' then
            local hex = text:match("^x(%x%x)", at + 1)
            local escaped = text:sub(at + 1, at + 1)
            table.insert(parts, hex and string.char(tonumber(hex, 16)) or ESCAPES[escaped] or escaped)
            at = at + (hex and 4 or 2)
          elseif char == "\\" and text:sub(at + 1, at + 1) == "'" then
            table.insert(parts, "'")
            at = at + 2
          else
            table.insert(parts, char)
            at = at + 1
          end
        end
        at = at + 1
        if at <= #text and not text:find("^%s", at) then
          return nil, { message = "Expected a blank behind the closing quote", offset = at }
        end
      else
        local plain = text:match("^[^%s\"']+", at)
        table.insert(parts, plain)
        at = at + #plain
      end
    end
    table.insert(words, { value = table.concat(parts), from = from, to = at - 1 })
  end
end

--- The words of a command as a list of strings, or nil and the problem.
function M.parse(text)
  local words, problem = M.words(text)
  return words and vim.tbl_map(function(word)
    return word.value
  end, words), problem
end

--- One command per line; # starts a comment.
function M.statements(text)
  local statements, at = {}, 1
  while at <= #text do
    local stop = (text:find("\n", at, true) or #text + 1) - 1
    local from = text:find("%S", at)
    if from and from <= stop and text:sub(from, from) ~= "#" then
      local trimmed = vim.trim(text:sub(from, stop))
      table.insert(statements, { text = trimmed, from = from, to = from + #trimmed - 1, stop = stop })
    end
    at = stop + 2
  end
  return statements
end

-- -- What a command does ---------------------------------------------------

local function set(text)
  local result = {}
  for word in text:gmatch("%S+") do
    result[word] = true
  end
  return result
end

-- Everything that is not in here may write.
M.READS = set([[
get mget strlen getrange substr exists type ttl pttl expiretime pexpiretime keys scan randomkey dbsize lcs
hget hmget hgetall hkeys hvals hlen hexists hscan hstrlen hrandfield httl hpttl hexpiretime hpexpiretime
lrange llen lindex lpos smembers sismember smismember scard sscan srandmember sinter sunion sdiff sintercard
zrange zrangebyscore zrangebylex zrevrange zrevrangebyscore zrevrangebylex zscore zmscore zcard zcount zlexcount
zrank zrevrank zscan zrandmember zinter zunion zdiff zintercard xrange xrevrange xlen xread xpending xinfo
geopos geodist geohash geosearch georadius_ro georadiusbymember_ro bitcount bitpos getbit bitfield_ro pfcount
info ping echo time select object dump sort_ro lolwut command auth hello quit reset multi exec discard watch unwatch
json.get json.mget json.type json.strlen json.objkeys json.objlen json.arrlen json.arrindex
ft.search ft.aggregate ft.info ft._list ft.explain ts.get ts.mget ts.range ts.revrange ts.info
]])
local READ_SUBCOMMANDS = {
  config = set("get help"),
  client = set("list info id getname help trackinginfo"),
  acl = set("list whoami getuser cat users help dryrun log"),
  cluster = set("info nodes slots shards myid keyslot countkeysinslot getkeysinslot links help"),
  memory = set("usage stats doctor malloc-stats help"),
  slowlog = set("get len help"),
  latency = set("latest history doctor graph histogram help"),
  pubsub = set("channels numsub numpat shardchannels shardnumsub help"),
  module = set("list help"),
  script = set("exists help"),
  ["function"] = set("list stats dump help"),
}
M.WRITES = set([[
set setnx setex psetex mset msetnx getset getdel getex append incr decr incrby decrby incrbyfloat setrange del unlink
expire pexpire expireat pexpireat persist rename renamenx copy move touch hset hsetnx hmset hdel hincrby hincrbyfloat
hexpire hpersist lpush rpush lpushx rpushx lpop rpop lset linsert lrem ltrim lmove blpop brpop blmove sadd srem spop
smove sinterstore sunionstore sdiffstore zadd zrem zincrby zpopmin zpopmax zremrangebyrank zremrangebyscore zrangestore
xadd xdel xtrim xgroup xack xclaim xautoclaim xreadgroup geoadd setbit bitop pfadd pfmerge publish eval evalsha fcall
json.set json.del json.merge json.numincrby json.arrappend
]])
local NOT_HERE = set("subscribe psubscribe ssubscribe unsubscribe punsubscribe sunsubscribe monitor sync psync")
local DANGERS = {
  flushall = "FLUSHALL deletes every key of every database",
  flushdb = "FLUSHDB deletes every key of the database",
  shutdown = "SHUTDOWN stops the server",
  keys = "KEYS blocks the server while it walks through all keys, SCAN does not",
  swapdb = "SWAPDB swaps two databases for every client",
}
for name in ([[config client acl cluster memory slowlog latency module script function debug replicaof slaveof failover
  migrate restore bgrewriteaof bgsave save]]):gmatch("%S+") do
  DANGERS[name] = DANGERS[name] or true
end

--- Why a command cannot work in a console; nil if it can.
function M.refusal(name)
  return NOT_HERE[name:lower()] and name:upper() .. " keeps sending, which is not supported here; use redis-cli"
end

--- As sql.classify().
function M.classify(statement)
  local words = M.parse(statement.text)
  if not words or not words[1] then
    return { first = "", reads = true } -- it does not run
  end
  local first, second = words[1]:lower(), (words[2] or ""):lower()
  local reads = M.READS[first] or (READ_SUBCOMMANDS[first] or {})[second] or NOT_HERE[first] or false
  local danger = DANGERS[first]
  if danger == true then
    danger = not reads and ("%s %s changes the server, not only data"):format(first:upper(), second:upper()) or nil
  end
  return {
    first = first,
    reads = reads,
    danger = danger,
    changes_schema = first == "select" or first == "flushdb" or first == "flushall" or first == "swapdb",
  }
end

--- Whether a command has a password in it.
function M.is_secret(statement)
  local text = " " .. statement.text:lower() .. " "
  return text:find("%sauth2?%s") ~= nil
    or text:find("^%s+acl%s+setuser%s") ~= nil
    or text:find("^%s+config%s+set%s.*pass") ~= nil
    or text:find("masterauth", 1, true) ~= nil
end

return M
