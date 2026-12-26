" .http files, as IntelliJ's HTTP client writes them
if exists("b:current_syntax")
  finish
endif
syntax include @httpJson syntax/json.vim
unlet! b:current_syntax
syntax include @httpJs syntax/javascript.vim
unlet! b:current_syntax

syntax region httpBody start=/^\s*[\[{]\(%\)\@!/ end=/^\ze\(###\|>\s\|>>\)/ contains=@httpJson,httpVariable keepend
syntax region httpScript matchgroup=Special start=/^\([<>]\s\+\|=\){%/ end=/%}/ contains=@httpJs keepend
syntax match httpHeader /^[A-Za-z0-9_-]\+:\s.*$/ contains=httpHeaderName,httpVariable
syntax match httpHeaderName /^[A-Za-z0-9_-]\+:/ contained
syntax match httpRequest /^\(GET\|POST\|PUT\|PATCH\|DELETE\|HEAD\|OPTIONS\|TRACE\|GRAPHQL\|WEBSOCKET\|GRPC\)\s.*$/ contains=httpMethod,httpVariable
syntax match httpMethod /^[A-Z]\+/ contained
syntax match httpFile /^\(<@\?\|>\|>>!\?\)\s\+[^{].*$/
syntax match httpGraphql /^\s*\(query\|mutation\|subscription\|fragment\)\>/
syntax match httpInclude /^\(run\|import\)\ze\s/
syntax match httpSeparator /^===.*$/
syntax match httpDefinition /^@[A-Za-z0-9_.-]\+\s*=.*$/ contains=httpVariable
syntax match httpComment /^\(#\|\/\/\).*$/ contains=httpOption
syntax match httpOption /@[a-z-]\+/ contained
syntax match httpTitle /^###.*$/
syntax match httpVariable /{{[^}]*}}/ containedin=ALLBUT,httpComment,httpTitle

highlight default link httpTitle Title
highlight default link httpMethod Keyword
highlight default link httpRequest Underlined
highlight default link httpHeaderName Identifier
highlight default link httpHeader String
highlight default link httpVariable Constant
highlight default link httpDefinition PreProc
highlight default link httpComment Comment
highlight default link httpOption Special
highlight default link httpGraphql Keyword
highlight default link httpInclude Include
highlight default link httpSeparator Title
highlight default link httpFile Special
let b:current_syntax = "http"
