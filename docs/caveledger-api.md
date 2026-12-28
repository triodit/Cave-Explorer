# CaveLedger interface, version 1

How Cave Explorer signs in to https://caveledger.org and downloads private caves. Agreed 26 December 2026.
The game side is `game/scripts/cave_ledger.gd`; a stand-in server for tests is in `tools/caveledger-mock/`.

Rules for everything below: HTTPS only, JSON in UTF-8, `Cache-Control: no-store` on every API response, no tokens in URLs or logs, and permission checked on the server for **every** request.

## 1 Approval page: `GET /app/authorize`
```
https://caveledger.org/app/authorize
  ?response_type=code
  &client_id=cave-explorer
  &redirect_uri=http%3A%2F%2F127.0.0.1%3A51234%2Fcallback
  &scope=packages%3Aread
  &state=RANDOM_FROM_APP
  &code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM
  &code_challenge_method=S256
```
1. Ask the user to sign in if they are not already. Use the existing sign-in page.
2. Show "Cave Explorer wants to list and download 3D cave packages you can open", the account name, and Approve and Deny buttons. **Always** require the click, even if they approved before.
3. Approve goes to `http://127.0.0.1:51234/callback?code=ONE_TIME_CODE&state=RANDOM_FROM_APP`.
4. Deny goes to `http://127.0.0.1:51234/callback?error=access_denied&state=RANDOM_FROM_APP`.

Must hold:
- Accept only `client_id=cave-explorer` and a redirect of exactly `http://127.0.0.1:<any port>/callback`. If either is wrong, show an error page and do not redirect.
- Require `code_challenge_method=S256`.
- The code works once, expires after 60 seconds, and is tied to the user, redirect address and code challenge.
- Protect the Approve button against cross-site requests (CSRF) and against being shown inside another page (`frame-ancestors 'none'`).

## 2 Token: `POST /api/v1/token`
```
Content-Type: application/x-www-form-urlencoded

grant_type=authorization_code&client_id=cave-explorer&code=ONE_TIME_CODE
&redirect_uri=http%3A%2F%2F127.0.0.1%3A51234%2Fcallback
&code_verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk
```
```json
{
  "access_token": "LONG_RANDOM_STRING",
  "token_type": "Bearer",
  "expires_in": 43200,
  "scope": "packages:read",
  "display_name": "Test Caver"
}
```
- Check that `BASE64URL(SHA256(code_verifier))` without padding equals the earlier `code_challenge`. The values above are the matching example pair from RFC 7636, so they work as a unit test.
- The token is random (at least 32 bytes), lasts 12 hours, and is stored on the server only as a hash. There is no refresh token in the first version.
- It must work **only** on the endpoints here, even for the owner or a sub-admin. It must never open website or admin functions.
- Changing the password or disabling the account must cancel all of that account's tokens.
- Errors here use the OAuth form: status 400 and `{"error": "invalid_grant"}`.

## 3 Sign out: `POST /api/v1/logout`
Send `Authorization: Bearer <token>`. Cancel that token and return 204, also if it had already expired. The app calls this at sign-out and on a normal exit. After a crash the token simply runs out.

## 4 List: `GET /api/v1/packages`
```
Authorization: Bearer <token>
Accept: application/json
User-Agent: CaveExplorer/<version>
```
```json
{
  "api_version": 1,
  "packages": [
    {
      "package_id": "p-7f3k9q2m",
      "cave_id": "c-51xw8d0a",
      "embedded_id": "mescla",
      "title": "Test cave A",
      "variant": "Small",
      "credit": "Jacek Szczygieł",
      "license": "CC BY 4.0",
      "revision": 1,
      "size_bytes": 1025411,
      "sha256": "53fced49d598971efe30dd5c45c221f419b44a380448c67ea93c72f5f112024a",
      "pack_format": "tiles-v1",
      "description": "Synthetic listing that uses an openly licensed scan.",
      "updated_at": "2026-12-26T00:00:00Z"
    }
  ]
}
```
- Include only `.cave` packages whose 3D files this account may open right now. Leave out raw scans and other model types.
- An account with nothing shared gets `"packages": []` and status 200.
- Send the whole list in one response, and never shorten it silently. Paging has to be agreed before lists get large.
- `variant` is optional: a short label that tells several packages of one cave apart, such as "Small" or "High quality".
- `size_bytes` can be more than 2,000,000,000 (see section 9). Send it as a whole number.
- `cave_id` stays the same for all packages of one cave. `access_expires_at` and thumbnails are left out of v1.

## 5 Download: `GET /api/v1/packages/{package_id}/download`
First request:
```
GET /api/v1/packages/p-7f3k9q2m/download?revision=1
Authorization: Bearer <token>
```
```
200 OK
Content-Type: application/octet-stream
Content-Length: 1025411
Accept-Ranges: bytes
Cache-Control: private, no-store, no-transform
ETag: "53fced49d598971efe30dd5c45c221f419b44a380448c67ea93c72f5f112024a"
```
Resume after 500,000 bytes:
```
Range: bytes=500000-
If-Range: "53fced49d598971efe30dd5c45c221f419b44a380448c67ea93c72f5f112024a"
```
```
206 Partial Content
Content-Range: bytes 500000-1025410/1025411
Content-Length: 525411
```
- If the ETag no longer matches, ignore the range and send the whole file with 200, as standard HTTP does.
- If `revision` is no longer current, return 409 `revision_changed`. The app then reloads the list.
- Send the file as it is, with no gzip or other changes on the way.
- Allow slow downloads. 1 GB at 10 Mbit/s takes about 14 minutes, so script time limits must not cut it off. Have the web server send the file rather than loading it into memory.
- A 10 GB package takes about 45 minutes at 4 MB/s, and more on slow lines. Every offset must work, also above 4 GB. If the
  connection drops, the app carries on by itself with a `Range` request.
- One download at a time per account. Answer a second one with 429 `rate_limited` and `Retry-After` in seconds. The app
  waits and tries again for up to ten minutes, so a resume right after a dropped connection gets through once the
  server has let go of the old one. The app itself also starts only one download at a time.
- The app may resume days later, after a new sign-in. A resume is an ordinary request with `Range` and `If-Range`.
- Do not redirect. The app does not follow redirects on any of these addresses, so that the token never goes anywhere else.

## 6 Errors
```json
{
  "error": {
    "code": "not_available",
    "message": "This package is not available to your account.",
    "request_id": "r-19c2"
  }
}
```
The app acts on `code` and shows its own wording. `message` must be safe to show and must not contain private details.

| Status | `code` | When |
|---|---|---|
| 401 | `token_invalid` | Missing, expired or cancelled token |
| 403 | `account_disabled` | The account is disabled |
| 404 | `not_available` | Does not exist, **or** not permitted. Always the same answer, so nobody can probe for private caves. |
| 409 | `revision_changed` | The file was replaced since the list was read |
| 416 | `range_invalid` | The requested range is outside the file |
| 429 | `rate_limited` | Too many requests, or a second download at the same time. Include `Retry-After` in seconds. |
| 500 | `server_error` | Unexpected failure |
| 503 | `unavailable` | Maintenance, or file storage is down. Include `Retry-After` if known. |

To let the app tell a disabled account from an expired sign-in, keep a record, for a limited time, that the cancelled token belonged to a disabled account, and answer 403 rather than 401.

## 7 Versioning
The version is in the path (`/api/v1/`). You may add fields at any time, and the app ignores ones it does not know. Removing or renaming a field, or changing what it means, needs `/api/v2/`.
People update the app slowly, so please keep v1 running for at least six months after a v2 appears.

## 8 Checks when a `.cave` is uploaded
Do this once per file and store the results:
1. Compute the exact size and SHA-256.
2. Read the first bytes. `CAVE` means password protected, and `PK` means ZIP. Reject anything else.
3. For a ZIP, read `cave.json` without unpacking the rest. Take `id`, `name`, `credit`, `license` and `format`, limit how much you read, and check the ID: 1 to 64 characters of `a-z 0-9 - _`.
4. For a password-protected file, the header after `CAVE` is: 1 byte version, 1 byte flags, 4 bytes header length (little-endian), then that many bytes of readable JSON with `id`, `name`, `credit` and `license`. The app rejects a header above 16,000,000 bytes.
5. Let the uploader correct the title, credit and licence in the listing. Treat all text from the file as untrusted.
6. On replacement, publish the new file and its `revision`, size and checksum together.

## 9 Size limits
| Kind of `.cave` | Cave Explorer 0.7 | 0.8 and newer |
|---|---|---|
| Not password protected | 2,000,000,000 bytes | 100,000,000,000 bytes |
| Password protected (`locked-v1`) | 1,000,000,000 bytes | 1,000,000,000 bytes |

- The app lists a package above its limit as "Too big for this version of Cave Explorer" and offers no download. Bigger
  packages can therefore be published without harm to people on 0.7, and nothing in the list needs to change for them.
- A big `.cave` is the same format as a small one: one ordinary ZIP. Above 4 GB it uses ZIP64, which Python's `zipfile` reads.
  `cave.json` is the first file in it. Nothing has to be split.
