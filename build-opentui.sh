#!/bin/bash
# build-opentui.sh — Compila OpenTUI nativo para macOS 10.15 (Catalina) en GitHub Actions → libopentui.a
# Uso: ./build-opentui.sh
set -euo pipefail

# ─── CONFIG ───
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKFLOW="build-opentui.yml"
BRANCH_PREFIX="opentui-build-"

# ─── VERIFICAR ───
if ! command -v gh &>/dev/null; then
  echo "❌ gh no está instalado. Instálalo con: brew install gh"
  exit 1
fi
if ! gh auth status &>/dev/null; then
  echo "❌ No estás autenticado en GitHub. Ejecuta: gh auth login"
  exit 1
fi
REPO_OWNER=$(gh api user --jq .login)
REPO_NAME="build-tools"

TIMESTAMP=$(date +%s)
TMP_BRANCH="${BRANCH_PREFIX}${TIMESTAMP}"
OUT_DIR="$HOME/BuildOutput/opentui-catalina_$(date +%Y%m%d_%H%M%S)"

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🔨 Compilando OpenTUI para Catalina 10.15"
echo "   Rama temporal: $TMP_BRANCH"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# ─── 1. PREPARAR RAMA TEMPORAL (solo para disparar workflow) ───
cd "$REPO_DIR"
git checkout -b "$TMP_BRANCH" 2>/dev/null || git checkout "$TMP_BRANCH"

# Commit vacío para disparar el workflow
git commit --allow-empty -m "Trigger OpenTUI build for Catalina ($TIMESTAMP)"

# ─── 2. ASEGURAR QUE EL REPO EXISTA EN GITHUB ───
if ! gh repo view "$REPO_OWNER/$REPO_NAME" &>/dev/null; then
  echo "📦 Creando repo privado $REPO_OWNER/$REPO_NAME ..."
  gh repo create "$REPO_NAME" --private --source=. --push --description "Build server (OpenTUI Catalina + iOS IPA)"
else
  git remote remove origin 2>/dev/null || true
  git remote add origin "https://github.com/$REPO_OWNER/$REPO_NAME.git"
  echo "📤 Subiendo trigger a GitHub (rama $TMP_BRANCH)..."
  git push -u origin "$TMP_BRANCH" 2>&1 | tail -3
fi

# Volver a main
git checkout main 2>/dev/null || git checkout master 2>/dev/null || true

# ─── 3. DISPARAR WORKFLOW ───
echo "🚀 Disparando GitHub Actions (build-opentui.yml)..."
gh workflow run "$WORKFLOW" \
  --repo "$REPO_OWNER/$REPO_NAME" \
  --ref "$TMP_BRANCH"

# Localizar el run
RUN_ID=""
for _ in $(seq 1 20); do
  sleep 5
  RUN_ID=$(gh run list --repo "$REPO_OWNER/$REPO_NAME" \
    --workflow="$WORKFLOW" --branch "$TMP_BRANCH" --limit 1 \
    --json databaseId --jq '.[0].databaseId' 2>/dev/null || true)
  [ -n "$RUN_ID" ] && break
done
if [ -z "$RUN_ID" ]; then
  echo "❌ No se encontró el run del workflow."
  gh api --method DELETE "repos/$REPO_OWNER/$REPO_NAME/git/refs/heads/$TMP_BRANCH" 2>/dev/null || true
  exit 1
fi

echo "⏳ Esperando build (run #$RUN_ID)... esto tarda 5-15 minutos"
gh run watch --repo "$REPO_OWNER/$REPO_NAME" "$RUN_ID" --interval 15 2>&1 | tail -5 || true

# Verificar estado
RUN_STATUS=$(gh run view --repo "$REPO_OWNER/$REPO_NAME" "$RUN_ID" --json conclusion --jq '.conclusion')
echo "📊 Estado del build: $RUN_STATUS"

if [ "$RUN_STATUS" != "success" ]; then
  echo "❌ El build falló. Ver logs:"
  echo "   https://github.com/$REPO_OWNER/$REPO_NAME/actions/runs/$RUN_ID"
  gh api --method DELETE "repos/$REPO_OWNER/$REPO_NAME/git/refs/heads/$TMP_BRANCH" 2>/dev/null || true
  exit 1
fi

# ─── 4. DESCARGAR libopentui.a ───
echo "📥 Descargando libopentui.a..."
mkdir -p "$OUT_DIR"
gh run download --repo "$REPO_OWNER/$REPO_NAME" "$RUN_ID" -D "$OUT_DIR" 2>&1 | tail -3

LIB_FILE=$(find "$OUT_DIR" -name "libopentui.a" | head -1)

# ─── 5. LIMPIAR RAMA TEMPORAL ───
echo "🧹 Limpiando rama temporal..."
gh api --method DELETE "repos/$REPO_OWNER/$REPO_NAME/git/refs/heads/$TMP_BRANCH" 2>/dev/null || true
cd "$REPO_DIR" && git checkout main 2>/dev/null || git checkout master 2>/dev/null || true
git branch -D "$TMP_BRANCH" 2>/dev/null || true

# ─── RESULTADO ───
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "✅ LIBOPENTUI.A LISTO: $LIB_FILE"
echo "   Tamaño: $(du -h "$LIB_FILE" 2>/dev/null | cut -f1)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "📦 PARA USARLO CON OPENCODE:"
echo "   export OPENTUI_LIB_DIR=\"$(dirname "$LIB_FILE")\""
echo "   # Luego recompila OpenCode CLI:"
echo "   cd /ruta/a/opencode-src/packages/cli-rs"
echo "   MACOSX_DEPLOYMENT_TARGET=10.15 cargo build --release -p opencode-cli --bin opencode-native"
echo ""