-- Made-up names, addresses and the like for {{$random.name.fullName}}: the
-- methods of Java Faker that requests use most.

local M = {}

local FIRST = {
  en = "James Mary Robert Linda Michael Susan David Karen Daniel Nancy Emma Oliver Ava Liam Sophia Noah",
  de = "Lukas Anna Felix Marie Jonas Lena Paul Emma Maximilian Hannah Leon Mia Jürgen Käthe",
  fr = "Louis Camille Gabriel Louise Jules Chloé Hugo Inès Étienne Zoé Raphaël Léa",
  es = "Hugo Lucía Martín Sofía Pablo María Álvaro Paula Íñigo Carmen Mateo Julia",
}
local LAST = {
  en = "Smith Johnson Williams Brown Jones Garcia Miller Davis Wilson Anderson Taylor Moore Clark Lewis",
  de = "Müller Schmidt Schneider Fischer Weber Meyer Wagner Becker Schäfer Koch Bauer Richter Weiß",
  fr = "Martin Bernard Dubois Thomas Robert Petit Durand Leroy Moreau Lefèvre Fournier Girard",
  es = "García Fernández González Rodríguez López Martínez Sánchez Pérez Gómez Ruiz Muñoz Álvarez",
}
local CITY = {
  en = "Springfield,Riverside,Franklin,Greenville,Bristol,Clinton,Fairview,Salem,Madison,Georgetown",
  de = "Berlin,Hamburg,München,Köln,Leipzig,Bremen,Nürnberg,Dresden,Freiburg,Münster",
  fr = "Paris,Lyon,Marseille,Toulouse,Nantes,Lille,Rennes,Orléans,Nîmes,Besançon",
  es = "Madrid,Barcelona,Valencia,Sevilla,Málaga,Bilbao,Zaragoza,Córdoba,Cádiz,Almería",
}
local STREET = {
  en = "Main Street,Oak Avenue,Maple Drive,Cedar Lane,Park Road,Washington Street,Lake View,Hill Street",
  de = "Hauptstraße,Schulstraße,Gartenweg,Bahnhofstraße,Lindenallee,Bergstraße,Kirchplatz",
  fr = "rue de la Paix,avenue Victor Hugo,rue des Écoles,boulevard Voltaire,rue du Moulin,place de l'Église",
  es = "Calle Mayor,Avenida de la Constitución,Calle Real,Paseo del Prado,Calle Nueva,Plaza España",
}
local COUNTRY = { en = "United States", de = "Deutschland", fr = "France", es = "España" }
local PHONE = {
  en = { "(###) 555-01##", "###-555-01##" }, de = { "0### ######", "01## #######" }, fr = { "01 ## ## ## ##", "06 ## ## ## ##" }, es = { "9## ### ###", "6## ### ###" },
}
local WORDS = "lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore et dolore magna aliqua enim minim veniam quis nostrud"
local STATES = "Alabama,Alaska,Arizona,California,Colorado,Florida,Georgia,Illinois,Maine,Nevada,Ohio,Oregon,Texas,Utah"
local COMPANY = "Group,Inc,LLC,and Sons,Partners"
local INDUSTRY = "Software,Banking,Education,Logistics,Insurance,Healthcare,Retail,Energy"
local COLOR = "red,green,blue,yellow,orange,purple,pink,brown,black,white,silver,teal"
local ADJECTIVE = "Small,Ergonomic,Rustic,Intelligent,Sleek,Practical,Durable,Lightweight"
local MATERIAL = "Steel,Wooden,Concrete,Plastic,Cotton,Granite,Rubber,Leather"
local PRODUCT = "Chair,Car,Computer,Gloves,Pants,Shirt,Table,Shoes,Hat,Lamp"
local DEPARTMENT = "Books,Movies,Music,Games,Electronics,Computers,Home,Garden,Toys,Clothing,Shoes,Sports"

local function pick(list, separator)
  local items = type(list) == "table" and list or vim.split(list, separator or ",")
  return items[math.random(#items)]
end

local function word(list)
  return pick(list, " ")
end

local function digits(pattern)
  return (pattern:gsub("#", function()
    return tostring(math.random(0, 9))
  end))
end

local function hex(length)
  local out = {}
  for i = 1, length do
    out[i] = ("%x"):format(math.random(0, 15))
  end
  return table.concat(out)
end

local function plain(text)
  local simple = { ["ä"] = "ae", ["ö"] = "oe", ["ü"] = "ue", ["ß"] = "ss" }
  text = vim.fn.tolower(text):gsub("[\195][\128-\191]", simple)
  -- é -> e: the base letter, without what is above it
  return (vim.fn.iconv(text, "utf-8", "ascii//TRANSLIT"):gsub("[^%w]", ""))
end

-- With the digit that makes the sum right, as shops check it.
local function luhn(number)
  local sum = 0
  for i = 1, #number do
    local digit = tonumber(number:sub(-i, -i)) * (i % 2 == 1 and 2 or 1)
    sum = sum + (digit > 9 and digit - 9 or digit)
  end
  return number .. (10 - sum % 10) % 10
end

local function ean(number)
  local sum = 0
  for i = 1, #number do
    sum = sum + tonumber(number:sub(i, i)) * (i % 2 == 0 and 3 or 1)
  end
  return number .. (10 - sum % 10) % 10
end

local function iban()
  local account = digits("##################") -- German: bank code and account
  local rest = 0
  for digit in (account .. "131400"):gmatch("%d") do -- "DE00" at the end
    rest = (rest * 10 + tonumber(digit)) % 97
  end
  return ("DE%02d%s"):format(98 - rest, account)
end

local function sentence(count)
  local words = {}
  for i = 1, count do
    words[i] = word(WORDS)
  end
  local text = table.concat(words, " ")
  return text:sub(1, 1):upper() .. text:sub(2) .. "."
end

local make = {}
make = {
  ["name.firstName"] = function(l) return word(FIRST[l]) end,
  ["name.lastName"] = function(l) return word(LAST[l]) end,
  ["name.fullName"] = function(l) return word(FIRST[l]) .. " " .. word(LAST[l]) end,
  ["name.name"] = function(l) return make["name.fullName"](l) end,
  ["name.username"] = function(l) return plain(word(FIRST[l])) .. "." .. plain(word(LAST[l])) end,
  ["name.prefix"] = function() return pick("Mr.,Mrs.,Ms.,Dr.") end,
  ["name.suffix"] = function() return pick("Jr.,Sr.,II,III,PhD") end,
  ["name.title"] = function() return pick("Senior,Lead,Chief,Junior") .. " " .. pick("Engineer,Designer,Manager,Analyst,Architect") end,
  ["address.city"] = function(l) return pick(CITY[l]) end,
  ["address.cityName"] = function(l) return pick(CITY[l]) end,
  ["address.streetName"] = function(l) return pick(STREET[l]) end,
  ["address.buildingNumber"] = function() return tostring(math.random(1, 999)) end,
  ["address.streetAddressNumber"] = function() return tostring(math.random(1, 999)) end,
  ["address.streetAddress"] = function(l)
    local number, street = math.random(1, 250), pick(STREET[l])
    return (l == "en" or l == "fr") and number .. " " .. street or street .. " " .. number
  end,
  ["address.zipCode"] = function() return math.random(1, 9) .. digits("####") end,
  ["address.state"] = function() return pick(STATES) end,
  ["address.stateAbbr"] = function() return pick("AL,AK,AZ,CA,CO,FL,GA,IL,ME,NV,OH,OR,TX,UT") end,
  ["address.country"] = function() return pick("France,Germany,India,Japan,Brazil,Canada,Kenya,Spain,Italy,Norway") end,
  ["address.countryCode"] = function() return pick("FR,DE,IN,JP,BR,CA,KE,ES,IT,NO") end,
  ["address.latitude"] = function() return ("%.6f"):format(math.random() * 180 - 90) end,
  ["address.longitude"] = function() return ("%.6f"):format(math.random() * 360 - 180) end,
  ["address.timeZone"] = function() return pick("Europe/Paris,Europe/Berlin,Asia/Kolkata,Asia/Tokyo,America/New_York") end,
  ["address.fullAddress"] = function(l)
    return ("%s, %s %s, %s"):format(make["address.streetAddress"](l), make["address.zipCode"](), pick(CITY[l]), COUNTRY[l])
  end,
  ["phoneNumber.phoneNumber"] = function(l) return digits(PHONE[l][1]) end,
  ["phoneNumber.cellPhone"] = function(l) return digits(PHONE[l][2]) end,
  ["company.name"] = function(l) return word(LAST[l]) .. " " .. pick(COMPANY) end,
  ["company.industry"] = function() return pick(INDUSTRY) end,
  ["company.suffix"] = function() return pick(COMPANY) end,
  ["company.profession"] = function() return pick("engineer,teacher,nurse,baker,lawyer,pilot") end,
  ["company.buzzword"] = function() return pick("scalable,seamless,robust,holistic,proactive") end,
  ["company.catchPhrase"] = function() return pick("Scalable,Seamless,Robust,Holistic") .. " " .. pick("solution,platform,strategy,interface") end,
  ["company.url"] = function(l) return "www." .. plain(word(LAST[l])) .. ".example.com" end,
  -- only addresses that cannot belong to anybody
  ["internet.emailAddress"] = function(l) return make["name.username"](l) .. "@example.com" end,
  ["internet.safeEmailAddress"] = function(l) return make["name.username"](l) .. "@example.com" end,
  ["internet.domainName"] = function(l) return plain(word(LAST[l])) .. ".example.com" end,
  ["internet.domainWord"] = function(l) return plain(word(LAST[l])) end,
  ["internet.url"] = function(l) return "www." .. plain(word(LAST[l])) .. ".example.com" end,
  ["internet.slug"] = function() return word(WORDS) .. "_" .. word(WORDS) end,
  ["internet.password"] = function() return hex(12) end,
  ["internet.uuid"] = function() return ("%s-%s-4%s-8%s-%s"):format(hex(8), hex(4), hex(3), hex(3), hex(12)) end,
  ["internet.ipV4Address"] = function() return ("%d.%d.%d.%d"):format(math.random(1, 223), math.random(0, 255), math.random(0, 255), math.random(1, 254)) end,
  ["internet.privateIpV4Address"] = function() return ("10.%d.%d.%d"):format(math.random(0, 255), math.random(0, 255), math.random(1, 254)) end,
  ["internet.ipV6Address"] = function()
    local parts = {}
    for i = 1, 8 do
      parts[i] = hex(4)
    end
    return table.concat(parts, ":")
  end,
  ["internet.macAddress"] = function() return (hex(12):gsub("(%x%x)", "%1:"):sub(1, -2)) end,
  ["internet.userAgentAny"] = function() return ("Mozilla/5.0 (X11; Linux x86_64; rv:%d.0) Gecko/20100101 Firefox/%d.0"):format(130, 130) end,
  ["lorem.word"] = function() return word(WORDS) end,
  ["lorem.character"] = function() return string.char(math.random(97, 122)) end,
  ["lorem.characters"] = function() return hex(32) end,
  ["lorem.sentence"] = function() return sentence(math.random(4, 10)) end,
  ["lorem.paragraph"] = function() return table.concat({ sentence(6), sentence(8), sentence(5) }, " ") end,
  ["number.digit"] = function() return digits("#") end,
  ["number.randomDigit"] = function() return digits("#") end,
  ["number.randomDigitNotZero"] = function() return tostring(math.random(1, 9)) end,
  ["number.randomNumber"] = function() return tostring(math.random(1, 99999999)) end,
  ["bool.bool"] = function() return tostring(math.random() < 0.5) end,
  ["color.name"] = function() return pick(COLOR) end,
  ["color.hex"] = function() return "#" .. hex(6) end,
  ["commerce.color"] = function() return pick(COLOR) end,
  ["commerce.department"] = function() return pick(DEPARTMENT) end,
  ["commerce.material"] = function() return pick(MATERIAL) end,
  ["commerce.productName"] = function() return pick(ADJECTIVE) .. " " .. pick(MATERIAL) .. " " .. pick(PRODUCT) end,
  ["commerce.price"] = function() return ("%.2f"):format(math.random(100, 99999) / 100) end,
  ["commerce.promotionCode"] = function() return pick("Super,Cool,Great,Special") .. pick("Deal,Price,Sale,Code") .. digits("######") end,
  -- numbers with the right check digits; the card is a test range of Visa
  ["finance.creditCard"] = function() return luhn("411111" .. digits("#########")) end,
  ["finance.iban"] = iban,
  ["finance.bic"] = function() return pick("ABCD,TEST,DEMO") .. "DEFFXXX" end,
  ["business.creditCardNumber"] = function() return luhn("411111" .. digits("#########")) end,
  ["business.creditCardType"] = function() return pick("visa,mastercard,american_express") end,
  ["business.creditCardExpiry"] = function() return ("%d-%02d-28"):format(tonumber(os.date("%Y")) + math.random(1, 4), math.random(1, 12)) end,
  ["code.ean13"] = function() return ean(digits("4###########")) end,
  ["code.ean8"] = function()
    local eight = ean("0" .. "0000" .. digits("#######"))
    return eight:sub(-8)
  end,
  ["code.isbn13"] = function() return ean(digits("978#########")) end,
  ["code.imei"] = function() return luhn(digits("35############")) end,
  ["crypto.md5"] = function() return hex(32) end,
  ["crypto.sha1"] = function() return hex(40) end,
  ["crypto.sha256"] = function() return hex(64) end,
  ["crypto.sha512"] = function() return hex(128) end,
  ["educator.university"] = function(l) return "University of " .. pick(CITY[l]) end,
  ["university.name"] = function(l) return "University of " .. pick(CITY[l]) end,
}

--- The value for "name.fullName", or for "locale.name.fullName" with a
--- locale; nil when it is not known.
function M.value(path, locale)
  local maker = make[(path:gsub("^locale%.", ""))]
  locale = (locale or "en"):lower():match("^%a+")
  return maker and FIRST[locale] and maker(locale) or nil
end

function M.names()
  return vim.fn.sort(vim.tbl_keys(make))
end

return M
