# Bazig Identity

Run `bazig migrate`, then `bazig serve`. Open /register and enter the development code printed to the local terminal. Use /forgot to request a password reset. A verified account can issue a profile token and revoke it from the account page.

Run `bazig test` for isolated browser, mail and API tests. Edit `src/controllers.zig`, the view models in `src/views.zig` and the native HTML templates in `resources/views`. To enable roles, set AUTH_RBAC=true before migrating. The /admin route requires the admin permission.

Pages and account emails use the `locale` cookie, then the browser's `Accept-Language` header, with English as the default. Edit `identity.json` for page text and `auth.json` for shared labels and mail in `resources/lang/en` and `resources/lang/fr`. Run `bazig lang:check --strict` to check translations.

By default, codes are printed to the terminal, which is allowed only with APP_ENV=development. To send them by email, set MAIL_MAILER=smtp, MAIL_HOST, MAIL_PORT, MAIL_FROM_ADDRESS and APP_URL. Optionally set MAIL_USERNAME, MAIL_PASSWORD and MAIL_SECURITY (starttls, tls or none). For durable delivery with retries, add MAIL_QUEUE_KEY, which must be 64 hex characters. You can generate one with `openssl rand -hex 32`. Codes are then sealed in a separate queue database. Queued messages keep the language selected on submission. Enable secure cookies over HTTPS in production.
