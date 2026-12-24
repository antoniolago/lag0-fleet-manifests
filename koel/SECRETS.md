# koel — segredos

Nada de valor sensivel em git (repo publico). Dois Secrets no namespace `koel`:

| Secret | Chaves | Origem |
|--------|--------|--------|
| `koel-env` | `APP_KEY` (`base64:` + 32 bytes), `SSO_OIDC_CLIENT_ID`, `SSO_OIDC_CLIENT_SECRET` | criado direto no cluster (`kubectl create secret`); copiar para item **Login** `koel-env` na org `kubernetes-secrets` do Vaultwarden (`namespaces=koel`) |
| `koel-pg-credentials` | `username`, `password` | CNPG bootstrap (`bootstrap.initdb.secret`); copiar para item `koel-pg-credentials` na mesma org |

Client OIDC no Pocket ID: `Koel`, id `4a14f546-a714-4f84-801e-a85e9beca208`,
callback `https://koel.lag0.com.br/auth/oidc/callback` (confidential, sem PKCE, `skipConsent`).

## SSO e' Koel Plus

No Koel 10 community o OIDC que o app implementa (`/auth/oidc/redirect` →
`OpenIDConnectCallbackController`) e' anotado com `#[RequiresPlus]`: sem licenca o
botao de SSO nao aparece (`collect_sso_providers()` devolve `[]`) e a rota da 404.
As envs `SSO_OIDC_*` ficam no Deployment (inofensivas no CE) e o SSO passa a
funcionar assim que a licenca for ativada:

```bash
kubectl -n koel exec deploy/koel -- php artisan koel:license:activate <LICENSE_KEY>
```

## Primeiro admin

`koel:init` em modo non-interactive cria `admin@koel.dev` / `KoelIsCool`. O e-mail
tem de ser igual ao do Pocket ID (`antonio@lag0.com.br`) para o SSO fazer merge
da conta na primeira entrada — o passo de bootstrap troca e-mail e senha.
