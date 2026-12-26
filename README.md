# spring-boot-neovim

**A Neovim setup for Spring Boot that works like IntelliJ's:** run configurations, a run window, a test
console, debugging, and completion and checks inside SpEL, pointcuts and queries.

It is built on [LazyVim](https://www.lazyvim.org) and
[spring-analyzer](https://github.com/AbineshDev01/spring-analyzer), a Java language server written in Rust
and forked from [java-analyzer](https://github.com/l0ng-ai/java-analyzer).

> [!IMPORTANT]
> **The Spring Boot parts are fully vibe coded**: written by AI agents from prompts. They have automated
> tests, but no human has reviewed them line by line.

## Requirements

- Linux or macOS (on Windows, use WSL)
- [Neovim](https://github.com/neovim/neovim/releases) 0.13 or newer
- A JDK (17 or newer for Spring Boot 3) and Maven (`mvn`, or the project's `mvnw`)
- `git`, `curl`, `unzip`, a C compiler, [ripgrep](https://github.com/BurntSushi/ripgrep) and
  [fd](https://github.com/sharkdp/fd)
- A terminal with a [Nerd Font](https://www.nerdfonts.com)

Only Maven projects can be run and tested; Gradle import is turned off.

## Install

**Try it next to your own configuration.** It keeps its own plugins and settings:

```sh
git clone https://github.com/AbineshDev01/spring-boot-neovim ~/.config/spring-boot-neovim
NVIM_APPNAME=spring-boot-neovim nvim
```

**Or make it your configuration**, after moving the current one aside:

```sh
mv ~/.config/nvim ~/.config/nvim.bak
mv ~/.local/share/nvim ~/.local/share/nvim.bak
git clone https://github.com/AbineshDev01/spring-boot-neovim ~/.config/nvim
nvim
```

The first start installs the plugins. The first Java file you open downloads the language server, once, and
verifies its checksum.

## First run

1. If the project was never built on this machine, run `mvn test` in it once. That downloads its
   dependencies, and the JUnit launcher the test console needs.
2. Open a Java file of the project: `cd my-app && nvim src/main/java/.../MyApplication.java`.
3. When `▶` appears next to `main`, press `<leader>jr` on that line. `<leader>` is the space bar.

## Keys

| Key or command | Does |
| --- | --- |
| `<leader>jr` / `<leader>jd` | run / debug the main class on this line |
| `:SpringBootConfigs` | edit run configurations: profiles, VM options, arguments, environment, `.env` file |
| `:SpringBootRun [name]` / `:SpringBootDebug [name]` | run / debug a configuration |
| `:SpringBootConsole` | show the run window |
| `K` on a key in `application*.yml`, `@Value` or an injected bean | the value that wins and what it hides; the bean that is injected and those left out |
| `<leader>je` | the whole Spring configuration, resolved: search it, `<CR>` jumps to the source, `Alt-s` shows secrets, `Ctrl-e` changes profiles |
| `<leader>jp` | look at the project with other profiles, or as a run configuration starts it |
| `<leader>jl` | the configuration of the running application (see below) |
| `<leader>jf` | refactor what is at the cursor: change signature, move, extract interface or superclass, pull up, push down, parameter object, invert boolean, and undo |
| `<leader>jg` | follow the gutter icon of this line: bean ↔ injection, method ↔ advice, event ↔ listener |
| `<leader>ja` | search all HTTP endpoints |
| `<leader>jE` | paste a URL and go to the method that answers it; `<leader>jg` does it for a path in a Java string ([more](docs/endpoints.md)) |
| `<leader>jW` | who calls this endpoint: tests, clients, `.http` files, front-end code ([more](docs/callers.md)) |
| `<leader>jh` | open a ready request for this controller method; `<CR>` sends it |
| `<leader>jo` | the running application: health, log levels, SQL logging, reload on save |
| `<leader>jt` | go to the test of a class or back; creates the test if there is none |
| `<leader>jm` | draft a migration from changed entities |
| `<leader>js` / `<leader>jx` | add a Spring starter to the pom / show version conflicts |
| `<leader>jc` | Docker Compose services: start, stop, logs |
| `<leader>tc` / `<leader>tA` / `<leader>tC` / `<leader>tX` | run the file / all tests with coverage / list the files / hide it |
| `<leader>tr` / `<leader>tt` / `<leader>tT` | run the nearest test / the file / all tests |
| `<leader>td` | debug the nearest test |
| `:SpringBootTestConsole` | show the test console |
| `<leader>db` | toggle a breakpoint |
| `:JdkList` / `:JdkSet 21` | list JDKs in `/usr/lib/jvm` / use one for this session |

**Run window:** `r` rerun, `s` stop, `d` debug, `o` open in the browser, `f` filter, `a` send input,
`<Tab>` next application, `<CR>` go to the stack frame, `q` hide.

**Test console:** `r` rerun, `R` rerun failed, `D` compare expected and actual, `[` / `]` older / newer run,
`t` sort by duration, `<CR>` go to the test or stack frame, `q` close.

The [full guide](https://github.com/AbineshDev01/spring-analyzer/blob/main/docs/run-configurations.md) has
the rest, with the known limitations. Everything else is standard
[LazyVim](https://www.lazyvim.org/keymaps).

Run configurations are stored in the project's `.java-analyzer/` folder, which ignores itself in git.

### Refactoring

Every refactoring shows a diff first and is computed again when you accept it. Files without unsaved
changes are saved; `:JavaRefactor undo` takes the last one back. For a whole class (extract
interface, move, ...) put the cursor on its name.

### HTTP requests

`<leader>jh` writes the request to `http/<Controller>.http`, in the format of IntelliJ's HTTP client:
URL, required parameters and a JSON body made from the request class. `{{token}}` and other unknown
variables are asked for and never saved. Endpoints that your `SecurityFilterChain` or `@PreAuthorize`
protects get the header for it, Basic or Bearer. It also works on GraphQL handlers (fields and variables
come from your schema) and `.graphqls` files, STOMP and WebSocket handlers, and methods of `.proto` files
and gRPC services. After a login request, `{{token}}` is the token of its
response and cookies are kept, both only until Neovim ends. Anything but reading from a remote server
asks first.

| In a `.http` file | |
|---|---|
| `<CR>` / `<leader>jA` | send this request / all of the file; the result appears next to each |
| `]]` / `[[` | next / previous request |
| `<leader>jH` | the last 50 responses of the project, also after a restart |
| `<leader>jv` | pick the environment of `http-client.env.json`; it is remembered |
| `gd` | go to the controller method that answers this request |
| `<leader>jT` | log in anew for an OAuth token (see below) |
| `<leader>jy` / `<leader>ji` | copy the request as `curl` / insert a copied `curl` command |
| `<leader>jF` | forget tokens, passwords, cookies and the earlier responses of the project |
| `:HttpImport` | requests from a Postman collection or environment, or an OpenAPI file (YAML or JSON) or address |
| in the response | `H` headers, `F` filter with JSONPath, `d` compare with an earlier one, `r` send again, `s` save, `x` stop a stream, `i` write to a WebSocket, `q` close |

Streams show while they arrive. A request to your application that no controller method answers gets a
hint. Uploads ask for the file when `<leader>jh` writes them. Methods, your endpoints, headers and variables are completed. Scripts work
as in IntelliJ and need [Node.js](https://nodejs.org); they cannot reach files or the network:

```http
### Create
# @timeout 10
< {% request.variables.set("name", "Pen"); %}
POST {{host}}/api/items
Content-Type: application/json

{ "name": "{{name}}", "amount": {{$random.integer(1, 10)}} }

> {%
  client.test("created", () => client.assert(response.status === 201));
  client.global.set("id", response.body.id);
%}
>>! created.json
```

Scripts can `import` other `.js` files and `await sleep(ms)`; imports in a `={% ... %}` block at the top
are there for all scripts of the file. Other options are `# @no-redirect`, `# @no-cookie-jar`, `# @no-log`
and `# @connection-timeout`.

`# @timeout 10` ends a request after ten seconds without new data, so streams may take longer. `HTTP/2`
after the address chooses the version.

Requests of other files:

```http
import ./login.http

run #Log in
run ./orders.http (@host=http://localhost:8081, @user=ann)
```

`{{$projectRoot}}`, `{{$env.NAME}}` and the `$shared` part of `http-client.env.json` work as in IntelliJ,
and so do client certificates (`SSLConfiguration`). Sending one of your environment variables to a remote
server asks first, also when a script has read it. Scripts have `$env`, `$random`, `crypto`, `btoa`, `URL`,
`client.global.headers` and `client.variables`.

A variable that is a list sends one request for each item, and JSONPath picks from it: with
`"users": [{ "id": 1 }, { "id": 2 }]` in the environment, `GET {{host}}/users/{{users[*].id}}` sends two.
In scripts `request.iteration()` says which one it is. `{{$random.name.fullName}}`,
`{{$random.address.city}}` and the like make up data; `<C-Space>` lists them.

`Authorization: Digest user password` logs in with Digest. `vim.g.http_client_proxy = "http://proxy:3128"`
sets a proxy for remote servers, else `https_proxy` and `no_proxy` count.

An import opens as a new file that `:w` keeps. Postman's scripts are not converted, and an OpenAPI
description has to be one file.

Other protocols, written as in IntelliJ:

```http
### GraphQL: errors are shown, ws:// addresses are for subscriptions
GRAPHQL {{host}}/graphql

query ($id: ID!) { book(id: $id) { title } }

{ "id": 1 }

### WebSocket (needs Node.js 22)
WEBSOCKET ws://localhost:8080/chat

first message
=== wait-for-server
second message

### gRPC: without a method, the services of the server
GRPC localhost:9090/shop.Orders/Get

{ "id": 1 }
```

gRPC uses `grpcurl`, downloaded once after asking. Servers without reflection need their `.proto` files in
`src/main/proto`.

`Authorization: Bearer {{$auth.token("my-login")}}` gets a token by OAuth 2, and a new one when it expires.
The settings are those of IntelliJ, in `http-client.env.json` (secrets belong in
`http-client.private.env.json`, which should not be committed):

```json
{ "dev": { "Security": { "Auth": { "my-login": {
  "Type": "OAuth2", "Grant Type": "Authorization Code", "PKCE": true, "Client ID": "app", "Scope": "openid",
  "Auth URL": "https://login.example.com/authorize", "Token URL": "https://login.example.com/token",
  "Redirect URL": "http://localhost:12345/callback"
} } } } }
```

`Client Credentials`, `Password` and `Device Authorization` work too, `Implicit` does not. The login opens
in your browser, so the redirect URL has to be allowed at the login server, on a port nothing else uses.

Earlier responses are stored in `~/.local/state`, readable only for you. Answers to logins, cookies and
the tokens and passwords in use are left out, but other private data in a response is not: `# @no-log`
keeps one request out, `vim.g.http_history = false` all of them.

Turn SQL logging on with `<leader>jo` and each response says how many statements the request ran,
and which ones repeat (N+1).

### While the application runs

Saving a Java file or resource compiles it. With `spring-boot-devtools` the application restarts;
under the debugger the changed method bodies are replaced. `<leader>jo` needs Actuator with
`--management.endpoints.web.exposure.include=health,env,loggers`.

`<leader>jm` starts the application once in the background, with the database of its run
configuration, so pending Flyway migrations run as on any start. Hibernate then writes what the
entities need. It only adds tables and columns: check drops, renames and changed types yourself.

Coverage uses JaCoCo, downloaded once after asking.

### Database

| Key | What it does |
| --- | --- |
| `<leader>D` | database window: data sources, schemas, tables, columns, keys. `?` lists its keys |
| `<leader>Dc` | console with completion, for SQL or what the database speaks; `<CR>` runs the statement, `<C-c>` cancels it, `<leader>De` explains it |
| `<leader>Dr` / `<leader>Dh` | last results / history |
| `<leader>Dq` / `<leader>Dt` | in Java: run the native `@Query` here / show the data of the `@Entity` here; also `MongoRepository` queries, `@Document` and `@RedisHash` |

Data sources come from `spring.datasource.*`, as the active profile and the run configuration
resolve them. `a` adds one, from the project (also as another profile sees it) or new; `e` edits
the settings: what you change is kept beside the project's files, the rest follows them.
`${VARIABLES}` are looked up in the run configuration, `.env` and the shell, and the form asks for
missing ones. The connection uses your project's own JDBC driver,
or one from `~/.m2`. Results are editable where the table has a primary key: `i` edits a value,
`o` adds and `dd` deletes a row, and `W` shows the SQL before anything is written.

While connected, the real schema is shared with your Java code: table and column completion, hover
and go to definition in native queries, and warnings for tables and columns that do not exist.

Mistakes in `.sql` files are marked while you type: by the database itself when connected, without
running anything, else against the last schema seen or your Flyway migrations.

Passwords are never written to disk, unless you choose to save one in `.env`. A source whose name, URL or profile looks like production
opens read-only; `R` changes that after asking. On SQL Server and Oracle this rests on
recognizing statements that write, so use an account without write access there.

**MongoDB, Redis/Valkey and Elasticsearch/OpenSearch** open in the same window, from
`spring.data.mongodb.*`, `spring.data.redis.*` and `spring.elasticsearch.*` or added with `a`:

| | Console | Data |
| --- | --- | --- |
| MongoDB | shell syntax: `db.users.find({age: {$gt: 3}}).limit(10)` | documents, editable by `_id`; `f` takes a filter like `{age: 3}` |
| Redis | a command per line, quoted as in `redis-cli` | keys by prefix; values, fields and expiry are editable; `f` takes a pattern |
| Elasticsearch | `GET /books/_search` with a JSON body below | documents, read-only; `f` takes `pages:>100` or a query |

`W` shows the exact commands here too, and writes all of them or none (a MongoDB without a replica set has no
transactions: there a failed batch is undone step by step). Commands that empty or drop
something ask first. MongoDB needs its Java driver in the project or in `~/.m2`; Elasticsearch needs
`curl` (`CURL_CA_BUNDLE` for a private certificate authority). Not supported: Redis Cluster,
Sentinel and `SUBSCRIBE`.

Tested with PostgreSQL 16, MySQL 8.4, H2, SQLite, CockroachDB 25.2, ClickHouse 26.8, MongoDB 8.0,
Valkey 9.2 and Elasticsearch 9.6. MariaDB, SQL Server, Oracle, DB2 and OpenSearch are supported but
untested. Any other database works if the project has its JDBC driver.

### Configuration of the running application

`<leader>jl` asks the application itself, through Spring Boot Actuator, and marks values that
differ from your files. The project needs `spring-boot-starter-actuator`, and the run
configuration these program arguments:

```
--management.endpoints.web.exposure.include=env --management.endpoint.env.show-values=always
```

Keep them in the run configuration, not in `application.yml`: they expose every value.

## Customize

- **Other languages:** `:LazyExtras`.
- **Your own plugins:** add a file to `lua/plugins/`.
- **Your own server build:** set `SPRING_ANALYZER=/path/to/spring-analyzer`.
- **Update:** `git pull`, then `:Lazy restore` for the plugin versions this setup was tested with.

## Troubleshooting

- **No `▶` or completion in Java files:** `:checkhealth vim.lsp` shows whether `java_analyzer` runs, and
  `:messages` whether its download failed. Restarting Neovim tries the download again.
- **Something else:** `:checkhealth lazyvim` lists missing tools.

## Tests

`tests/spring_run/run.sh` runs all suites against real Spring Boot applications (Linux, needs their jars in
`~/.m2`); `run.sh console` runs one.
`tests/database/run.sh` does the same for the database window, on H2 and SQLite; probes for other databases
need a url and are skipped without one.

## License

[Apache-2.0](LICENSE), like the LazyVim starter this began from.
