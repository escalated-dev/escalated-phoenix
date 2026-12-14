# Browser extensions

Install the shared frontend 0.12.14 or later and run the ExtensionConsent migration. Mount escalated_routes with api: true and enable api_tokens_enabled. GET /support/api/v1/meta advertises the connect URL only when API tokens are accepted.

Keep session, Inertia, CSRF protection and the current user assignment on browser routes. The session-bound token from Inertia travels in X-CSRF-Token or X-XSRF-Token. Return the signed-in user to the verified local return_to path after /login. Bearer API requests to POST /support/api/v1/auth/exchange and POST /support/api/v1/auth/revoke are independent of browser sessions.

Check the displayed extension ID before granting access. Each approval grants a 60-second code for one S256 exchange. The exchange checks current tenant membership and agent access. A replay revokes the issued token. Agents can also disconnect at /support/agent/browser-extensions.

The exchange limiter allows ten attempts per IP per minute per node. Apply an upstream shared limit if serving from multiple nodes.
