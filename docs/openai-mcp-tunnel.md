# OpenAI Secure MCP Tunnel

Runs a private stdio MCP server on Hostenv.

## Project configuration

```nix
{ pkgs, ... }:
{
  services.openai-mcp-tunnel = {
    enable = true;
    tunnelId = "tunnel_0123456789abcdef0123456789abcdef"; # replace with your tunnel id
    command = [ "${pkgs.myMcpServer}/bin/my-mcp-server" "--stdio" ];
  };
  environments.main = { enable = true; type = "production"; };
}
```

`myMcpServer` is the derivation containing your application.

`tunnelId` is provided by OpenAI, when you create the tunnel in your OpenAI
workspace.

## Secrets

Ask your hosting provider to supply a secret named `openai_tunnel_api_key`
for the environment, following the [provider secrets guide](provider-secrets.md).
The secret must contain the OpenAI tunnel runtime API key, with permission to
use the tunnel. Do not use an admin key.

Hostenv requests this secret automatically and reads it from
`/run/secrets/<environment-user>/openai_tunnel_api_key`.

Project-managed secrets are tracked in #4.

## References

- https://developers.openai.com/api/docs/guides/secure-mcp-tunnels
- https://github.com/openai/tunnel-client/blob/v0.0.21/docs/configuration.md
- https://github.com/openai/tunnel-client/releases/tag/v0.0.21
