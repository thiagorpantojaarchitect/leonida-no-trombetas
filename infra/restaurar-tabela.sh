#!/usr/bin/env bash
# Restauração de tabela DynamoDB arquivada (INACCESSIBLE_ENCRYPTION_CREDENTIALS, 14/12/2026).
# Rodar no Mac, na raiz do repositório, com o aws login feito:  bash infra/restaurar-tabela.sh
# Para sozinho se: conta errada, tabela não arquivada, restauração vazia, plano com destroy/replace, ou sem confirmação.
set -euo pipefail

REGIAO=us-east-1
CONTA=494110627220
ANTIGA=leonida-trombetas-cadastros
NOVA=leonida-trombetas-cadastros-v2
RECURSO=aws_dynamodb_table.cadastros
BRANCH=correcao-tabela-v2
RAIZ="$(cd "$(dirname "$0")/.." && pwd)"
DATA="$(date +%Y%m%d-%H%M%S)"

passo() { printf '\n== %s ==\n' "$1"; }
pare()  { printf '\nPAREI: %s\n' "$1"; exit 1; }

passo "0. Conta e branch"
ATUAL="$(aws sts get-caller-identity --query Account --output text)"
[ "$ATUAL" = "$CONTA" ] || pare "conta $ATUAL, esperada $CONTA"
cd "$RAIZ"; [ "$(git branch --show-current)" = "$BRANCH" ] || git switch "$BRANCH"
echo "ok: conta $ATUAL, branch $BRANCH"
LOCAIS="$(git status --porcelain -- infra | grep -v "^?? infra/_historico" | grep -v "infra/cadastro.tf" || true)"
if [ -n "$LOCAIS" ] && [ "${PERMITIR_ALTERACOES_LOCAIS:-0}" != "1" ]; then
  echo "$LOCAIS"; pare "há alterações locais em infra/ que entrariam no apply (acima). Faça commit ou stash delas, ou rode com PERMITIR_ALTERACOES_LOCAIS=1 para aplicá-las junto"
fi

passo "1. Restaurar $ANTIGA em $NOVA"
if aws dynamodb describe-table --region "$REGIAO" --table-name "$NOVA" >/dev/null 2>&1; then
  echo "a tabela $NOVA já existe: pulo a restauração"
else
  ESTADO="$(aws dynamodb describe-table --region "$REGIAO" --table-name "$ANTIGA" --query Table.TableStatus --output text)"
  [ "$ESTADO" = "ARCHIVED" ] || pare "$ANTIGA está $ESTADO, não ARCHIVED"
  BACKUP="$(aws dynamodb describe-table --region "$REGIAO" --table-name "$ANTIGA" --query Table.ArchivalSummary.ArchivalBackupArn --output text)"
  echo "backup: $BACKUP"
  aws dynamodb restore-table-from-backup --region "$REGIAO" --target-table-name "$NOVA" \
    --backup-arn "$BACKUP" --sse-specification-override Enabled=false \
    --query TableDescription.TableStatus --output text
  echo "aguardando a tabela ficar ativa (alguns minutos)..."
fi
aws dynamodb wait table-exists --region "$REGIAO" --table-name "$NOVA"
ITENS="$(aws dynamodb scan --region "$REGIAO" --table-name "$NOVA" --select COUNT --query Count --output text)"
echo "itens restaurados: $ITENS"
[ "$ITENS" -gt 0 ] || echo "AVISO: tabela restaurada sem itens (pode ser normal se não havia cadastros)"

passo "2. Terraform: estado"
cd "$RAIZ/infra"
INIT=""; [ -f backend.hcl ] && INIT="-backend-config=backend.hcl"
terraform init -input=false $INIT >/dev/null
terraform state pull > "../estado-antes-restauracao_$DATA.tfstate"
echo "cópia do estado: estado-antes-restauracao_$DATA.tfstate (rollback: terraform state push nesse arquivo)"
ID_ATUAL="$(terraform state show -no-color "$RECURSO" 2>/dev/null | awk -F'"' '/^ *id *=/{print $2; exit}' || true)"
if [ "$ID_ATUAL" = "$NOVA" ]; then
  echo "o estado já aponta para $NOVA"
else
  [ -n "$ID_ATUAL" ] && terraform state rm "$RECURSO"
  terraform import -input=false "$RECURSO" "$NOVA"
fi

passo "3. Plano"
terraform plan -input=false -no-color -out plano.tfplan > "../plano-restauracao_$DATA.txt" || pare "plan falhou; veja plano-restauracao_$DATA.txt"
grep -E '^Plan:|will be (created|updated|destroyed)|must be replaced|No changes' "../plano-restauracao_$DATA.txt" || true
if grep -qE 'will be destroyed|must be replaced' "../plano-restauracao_$DATA.txt"; then
  pare "o plano tem destroy/replace. Nada foi aplicado. Me mande o arquivo plano-restauracao_$DATA.txt"
fi

passo "4. Aplicar"
read -r -p "O plano acima só cria/altera no lugar. Aplicar em produção? (s/N) " R
[ "$R" = "s" ] || pare "apply não confirmado; nada foi aplicado"
terraform apply -input=false plano.tfplan

passo "5. Branch e PR"
cd "$RAIZ"
git push -u origin "$BRANCH"
command -v gh >/dev/null && gh pr create --base main --head "$BRANCH" --fill || true
echo; echo "PRONTO: $NOVA no ar. Falta juntar o PR na main para o código ficar igual ao aplicado."
