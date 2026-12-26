# From an address to its method, and the whole address in the controller

## The whole address

Behind each mapping annotation stands what it adds up to: context path, class and method together.

```java
@RequestMapping("/api/users")
class UserController {
  @GetMapping("/{id}")     GET /shop/api/users/{id}
```

It follows while you type. `:SpringEndpointPaths` hides and shows it; `vim.g.spring_endpoint_paths = false` turns it off.

## Go to the method

| Key | Command | |
| --- | --- | --- |
| `<leader>jg` | | in Java, on a string with an address: go to the method that answers it |
| `<leader>jE` | `:SpringEndpoint [METHOD] [address]` | the same in any file; without an address at the cursor it asks |
| `<leader>ja` | | all endpoints, to search |
| `gd` | | in a `.http` file |

Example: the browser shows an error for `https://shop.example.org/shop/api/users/5?tab=1`. Copy the address, press
`<leader>jE`, paste, `<CR>`. The cursor is on `UserController.one`; if `PUT` and `DELETE` have the same path, you choose (or type
`GET` before the address). `<C-o>` goes back.

In a test, press `<leader>jg` on the string of `mvc.perform(put("/api/users/{id}", 1))`: `put` is taken into account.

Limits: host and port are ignored, so an address of another server can lead to a method here. An address without the
context path is found too. Of several methods the one with the fewest variables is taken; if that is not enough, you choose.

## To test by hand

1. Open a controller with a class mapping → each mapping shows its whole address.
2. Change the class mapping, wait a second → all of them follow.
3. `:SpringEndpointPaths` twice → hidden, shown.
4. `<leader>jg` on the address in a MockMvc test → the method; on a line with a bean icon → the bean, as before.
5. `<leader>jE` in a TypeScript file on `` `/api/users/${id}` `` → the method.
6. `:SpringEndpoint DELETE /api/users/5` where only GET exists → a message says what exists.
