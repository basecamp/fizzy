# Fizzy API

Fizzy has an API that allows you to integrate your application with it or to create
a bot to perform various actions for you.

## API Endpoints

- [Authentication](sections/authentication.md)
- [Identity](sections/identity.md)
- [Account](sections/account.md)
- [Boards](sections/boards.md)
- [Columns](sections/columns.md)
- [Cards](sections/cards.md)
- [Pins](sections/pins.md)
- [Steps](sections/steps.md)
- [Comments](sections/comments.md)
- [Reactions](sections/reactions.md)
- [Tags](sections/tags.md)
- [Users](sections/users.md)
- [Activities](sections/activities.md)
- [Notifications](sections/notifications.md)
- [Rich Text](sections/rich_text.md)
- [Exports](sections/exports.md)
- [Webhooks](sections/webhooks.md)

## Authentication

There are two ways to authenticate with the Fizzy API:

1. **Personal access tokens** - Long-lived tokens for scripts and integrations
2. **Magic link authentication** - Session-based authentication for native apps

Read the [authentication guide](sections/authentication.md) to get started.

## Caching

Most endpoints return [ETag](https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/ETag) and [Cache-Control](https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Cache-Control) headers. You can use these to avoid re-downloading unchanged data.

### Using ETags

When you make a request, the response includes an `ETag` header:

```
HTTP/1.1 200 OK
ETag: "abc123"
Cache-Control: max-age=0, private, must-revalidate
```

On subsequent requests, include the ETag value in the `If-None-Match` header:

```
GET /1234567/cards/42.json
If-None-Match: "abc123"
```

If the resource hasn't changed, you'll receive a `304 Not Modified` response with no body, saving bandwidth and processing time:

```
HTTP/1.1 304 Not Modified
ETag: "abc123"
```

If the resource has changed, you'll receive the full response with a new ETag.

__Example in Ruby:__

```ruby
# Store the ETag from the response
etag = response.headers["ETag"]

# On next request, send it back
headers = { "If-None-Match" => etag }
response = client.get("/1234567/cards/42.json", headers: headers)

if response.status == 304
  # Nothing to do, the card hasn't changed
else
  # The card has changed, process the new data
end
```

## Reading your own writes

Fizzy serves reads from database replicas, which can trail a write by a moment. To read something you just
changed, echo the token the write gave you.

A successful write (`POST`, `PUT`, `PATCH` or `DELETE` answered with a `2xx` or `3xx`) may answer a
`Fresh-After` header: an opaque token, good for 15 seconds. Send it back on a `GET` or `HEAD` to the same
account, with the same credential, and Fizzy reads from a database that has your write, waiting briefly if
it must:

```
POST /1234567/boards/5/cards.json
→ 201 Created
  Fresh-After: v1.Xk3…

GET /1234567/cards/42.json
Fresh-After: v1.Xk3…
→ 200 OK
  Freshness: fresh
```

The response says what it could promise in a `Freshness` header:

| `Freshness` | Meaning |
|-------------|---------|
| `fresh` | The read saw every write the tokens name. |
| `stale` | The replica hadn't caught up within the wait, so the read may miss your write. It's sent with `Cache-Control: private, no-store` and no `ETag` or `Last-Modified`, so nothing keeps it. Retry shortly if you need the write. |
| (absent) | No promise either way: the request sent no token Fizzy could use, or Fizzy couldn't check. |

- Send up to 4 tokens, comma-separated, in one `Fresh-After` header of at most 2,048 bytes. The read is
  `fresh` only when it has every one.
- A token that's expired, malformed, over those limits, or from another account or credential is ignored,
  never an error.
- Writes ignore `Fresh-After`; they always go to the primary database.
- A token covers reads of the database. It doesn't reach search results, work done later in background jobs
  (notifications, webhooks, exports), or anything cached in front of the database.
- Fizzy installs without replicas never send `Fresh-After` or `Freshness`: every read is already fresh.

In the browser, Fizzy does this for you with a short-lived cookie set by the write's response (including its
redirect), so the page you land on shows what you just did.

## Error Responses

When a request fails, the API response will communicate the source of the problem through the HTTP status code.

| Status Code | Description |
|-------------|-------------|
| `400 Bad Request` | The request was malformed or missing required parameters |
| `401 Unauthorized` | Authentication failed or access token is invalid |
| `403 Forbidden` | You don't have permission to perform this action |
| `404 Not Found` | The requested resource doesn't exist or you don't have access to it |
| `422 Unprocessable Entity` | Validation failed (see error response format above) |
| `500 Internal Server Error` | An unexpected error occurred on the server |

Authentication failures carry a `WWW-Authenticate: Bearer` challenge (RFC 6750) that says what went wrong:

- A request with no credentials is redirected to sign in (`302` to `/session/new`), JSON included.
- An access token that is expired, revoked or unknown gets `401` with `error="invalid_token"`. For an OAuth token, refresh it and retry.
- A read-only token used to change data gets `error="insufficient_scope", scope="write"`: `403` for an OAuth app's token, `401` for a personal access token. Refreshing won't help: get a token with write access.

```
WWW-Authenticate: Bearer realm="Application", resource_metadata="https://app.fizzy.do/.well-known/oauth-protected-resource", error="invalid_token", error_description="The access token is expired, revoked, or invalid"
```

When the server offers OAuth, `resource_metadata` points to its protected resource metadata (RFC 9728), from which a client can find the authorization server.

If a request contains invalid data for fields, such as entering a string into a number field, in most cases the API will respond with a `500 Internal Server Error`. Clients are expected to perform some validation on their end before making a request.

A validation error will produce a `422 Unprocessable Entity` response, which will sometimes be accompanied by details about the error:

```json
{
  "avatar": ["must be a JPEG, PNG, GIF, or WebP image"]
}
```

## Pagination

All endpoints that return a list of items are paginated. The page size can vary from endpoint to endpoint,
and we use a dynamic page size where initial pages return fewer results than later pages.

If there are more results to fetch, the response will include a `Link` header with a `rel="next"` link to the next page of results:

```bash
curl -H "Authorization: Bearer put-your-access-token-here" -H "Accept: application/json" -v http://app.fizzy.localhost:3006/686465299/cards
# ...
< link: <http://app.fizzy.localhost:3006/686465299/cards?page=2>; rel="next"
# ...
```

## List parameters

When an endpoint accepts a list of values as a parameter, you can provide multiple values by repeating the parameter name:

```
?tag_ids[]=tag1&tag_ids[]=tag2&tag_ids[]=tag3
```

List parameters always end with `[]`.

## File Uploads

Some endpoints accept file uploads. To upload a file, send a `multipart/form-data` request instead of JSON.
You can combine file uploads with other parameters in the same request.

__Example using curl:__

```bash
curl -X PUT \
  -H "Authorization: Bearer put-your-access-token-here" \
  -F "user[name]=David H. Hansson" \
  -F "user[avatar]=@/path/to/avatar.jpg" \
  http://app.fizzy.localhost:3006/686465299/users/03f5v9zjw7pz8717a4no1h8a7
```

## Rich Text Fields

Some fields accept rich text content. These fields accept HTML input, which will be sanitized to remove unsafe tags and attributes.

See the [rich text guide](sections/rich_text.md) for more information, including how to attach files to rich text fields using the direct upload flow.


