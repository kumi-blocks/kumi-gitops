# dev-issuer

O emissor de tokens de dev (`dev-issuer` no `kumi-tools`), só para o ambiente de dev. Usa o `kumi-common` publicado em `oci://ghcr.io/kumi-labs/charts` e vive só neste repositório: não é publicado no GHCR.

- Deployment e Service `dev-issuer`, porta 8085: `/.well-known/jwks.json` e `/oauth2/token`.
- `DEV_ISSUER_TENANTS` define quais tenants têm chave no JWKS. Um token do `make token` para um tenant fora da lista é recusado.
- `components.api.expose.enabled` publica a porta 8085 no nó.
