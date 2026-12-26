# Who calls this endpoint

With the cursor in a controller method, `<leader>jW` (`:SpringEndpointCallers`) lists the requests that go
to it: tests (MockMvc, WebTestClient, RestTemplate ...), `@FeignClient` and `@HttpExchange` interfaces, `.http` files
and front-end sources. One result is opened at once, several are offered in a list. Needs `rg`.

For `@GetMapping("/users/{id}")` under `/api`:

```
http/users.http:3  GET {{host}}/api/users/1  GET {{host}}/api/users/1
web/users.ts:12  GET /api/users/${id}  return fetch(`/api/users/${id}`)
```

`/api/users/search` is not listed when it has a method of its own, nor is a `POST` to the same path.
A `?` stands for a method that the code around the path does not tell.

## Limits

- Paths in constants are shown where the constant is written, not where it is used.
- Paths put together in other ways than `"/users/" + id` are left out, and so are those relative to a base URL
  set elsewhere (`baseUrl("http://host/api")` with `.uri("/users")`), unless the rest is the whole path of the endpoint.
- Files are read from disk: save first. Ignored files, `node_modules`, `target`, `build` and `dist` are skipped.
- At most 500 results. A path without a fixed part (`/`, `/{id}`) cannot be searched for.

## To test by hand

1. Cursor in a `GET /api/users/{id}` method with a MockMvc test `get("/api/users/{id}", 1)` and a request in a
   `.http` file → a list with both; choosing one jumps to its line.
2. The same with a `delete("/api/users/1")` in the test → it is not listed.
3. An endpoint without calls → "No calls of ... found".
4. A method mapped to two paths → you are asked which one first.
5. A `@FeignClient(path = "/api")` interface with `@GetMapping("/users/{id}")` → it is listed.
6. `"/api/users/" + id` is listed, `"/api/users/" + id + "/orders"` is not.
7. `requestMatchers("/api/users/1")` in the security configuration → not listed.
