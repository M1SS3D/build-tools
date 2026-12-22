#!/bin/bash
# build.sh — Compila CUALQUIER proyecto Xcode en GitHub Actions (Xcode 26) → IPA unsigned → listo para SideStore/LiveContainer
# Uso: ./build.sh /ruta/al/proyecto.xcodeproj   o   ./build.sh /ruta/a/la/carpeta/del/proyecto
set -euo pipefail

# ─── CONFIG ───
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"   # carpeta build-tools
REPO_OWNER=""                                # se obtiene tras gh auth login
WORKFLOW="build-ipa.yml"
BRANCH_PREFIX="build-"

# ─── VERIFICAR ───
if ! command -v gh &>/dev/null; then
  echo "❌ gh no está instalado. Instálalo con: brew install gh  (o descarga de github.com/cli/cli/releases)"
  exit 1
fi
if ! gh auth status &>/dev/null; then
  echo "❌ No estás autenticado en GitHub. Ejecuta: gh auth login"
  exit 1
fi
REPO_OWNER=$(gh api user --jq .login)
REPO_NAME="build-tools"

LOCAL_PROJECT="${1:?Uso: ./build.sh /ruta/al/proyecto}"
SCHEME="${2:-}"

if [ ! -d "$LOCAL_PROJECT" ]; then
  echo "❌ No existe: $LOCAL_PROJECT"
  exit 1
fi
PROJECT_NAME=$(basename "$LOCAL_PROJECT" | sed 's/\.xcodeproj$//')
TIMESTAMP=$(date +%s)
TMP_BRANCH="${BRANCH_PREFIX}${PROJECT_NAME}-${TIMESTAMP}"
OUT_DIR="$HOME/BuildOutput/${PROJECT_NAME}_$(date +%Y%m%d_%H%M%S)"

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🔨 Compilando: $PROJECT_NAME"
echo "   Rama temporal: $TMP_BRANCH"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# ─── 1. PREPARAR RAMA TEMPORAL CON EL CÓDIGO ───
cd "$REPO_DIR"
git checkout -b "$TMP_BRANCH" 2>/dev/null || git checkout "$TMP_BRANCH"

# Limpiar carpeta app-source anterior y copiar el proyecto
rm -rf app-source
mkdir -p app-source

# Exclusiones por defecto + .buildignore opcional del proyecto.
# .buildignore: un patrón por línea (estilo rsync). Sirve para NO subir
# carpetas pesadas o ajenas a la app (ej. LumenMusic-Rust, IPAs viejas).
EXCLUDES=(--exclude=build/ --exclude=DerivedData/ --exclude=.git/ --exclude=Pods/ --exclude=.DS_Store)
BUILDIGNORE="$LOCAL_PROJECT/.buildignore"
SRC_DIR="$LOCAL_PROJECT"
if [[ "$LOCAL_PROJECT" == *.xcodeproj ]]; then
  # Si pasan el .xcodeproj, la raíz del proyecto es la carpeta padre
  SRC_DIR="$(dirname "$LOCAL_PROJECT")"
  BUILDIGNORE="$(dirname "$LOCAL_PROJECT")/.buildignore"
fi
if [ -f "$BUILDIGNORE" ]; then
  echo "📄 Aplicando exclusiones de: $BUILDIGNORE"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"                                # quitar comentarios
    [ -n "${line//[[:space:]]/}" ] && EXCLUDES+=("--exclude=$line")
  done < "$BUILDIGNORE"
fi

if command -v rsync &>/dev/null; then
  rsync -a "${EXCLUDES[@]}" "$SRC_DIR/" app-source/
else
  # Fallback sin rsync (luego se borran las carpetas pesadas a mano)
  cp -R "$SRC_DIR"/. app-source/
  rm -rf app-source/build app-source/DerivedData app-source/.git app-source/Pods 2>/dev/null || true
fi

git add app-source/
git commit -m "Build source: $PROJECT_NAME ($TIMESTAMP)" --allow-empty

# ─── 2. ASEGURAR QUE EL REPO EXISTA EN GITHUB ───
if ! gh repo view "$REPO_OWNER/$REPO_NAME" &>/dev/null; then
  echo "📦 Creando repo privado $REPO_OWNER/$REPO_NAME ..."
  gh repo create "$REPO_NAME" --private --source=. --push --description "iOS build server (Xcode 26, unsigned IPA)" 2>&1 | tail -2
else
  git remote remove origin 2>/dev/null || true
  git remote add origin "https://github.com/$REPO_OWNER/$REPO_NAME.git"
  echo "📤 Subiendo código a GitHub (rama $TMP_BRANCH)..."
  git push -u origin "$TMP_BRANCH" 2>&1 | tail -3
fi

# Si el repo ya existía, asegurar que el workflow esté en main/master
git checkout main 2>/dev/null || git checkout master 2>/dev/null || true

# ─── 3. DISPARAR WORKFLOW ───
echo "🚀 Disparando GitHub Actions..."
gh workflow run "$WORKFLOW" \
  --repo "$REPO_OWNER/$REPO_NAME" \
  --ref "$TMP_BRANCH" \
  ${SCHEME:+-f scheme="$SCHEME"} \
  -f configuration="Release"

# gh workflow run no devuelve el ID del run (gh < 2.62 no soporta --json aquí):
# se localiza el run recién creado preguntando por la rama temporal.
RUN_ID=""
for _ in $(seq 1 20); do
  sleep 5
  RUN_ID=$(gh run list --repo "$REPO_OWNER/$REPO_NAME" \
    --workflow="$WORKFLOW" --branch "$TMP_BRANCH" --limit 1 \
    --json databaseId --jq '.[0].databaseId' 2>/dev/null || true)
  [ -n "$RUN_ID" ] && break
done
if [ -z "$RUN_ID" ]; then
  echo "❌ No se encontró el run del workflow tras dispararlo."
  gh api --method DELETE "repos/$REPO_OWNER/$REPO_NAME/git/refs/heads/$TMP_BRANCH" 2>/dev/null || true
  exit 1
fi

echo "⏳ Esperando build (run #$RUN_ID)... esto tarda 3-6 minutos"
gh run watch --repo "$REPO_OWNER/$REPO_NAME" "$RUN_ID" --interval 15 2>&1 | tail -5 || true

# Verificar estado
RUN_STATUS=$(gh run view --repo "$REPO_OWNER/$REPO_NAME" "$RUN_ID" --json conclusion --jq '.conclusion')
echo "📊 Estado del build: $RUN_STATUS"

if [ "$RUN_STATUS" != "success" ]; then
  echo "❌ El build falló. Ver logs:"
  echo "   https://github.com/$REPO_OWNER/$REPO_NAME/actions/runs/$RUN_ID"
  # Limpiar rama
  gh api --method DELETE "repos/$REPO_OWNER/$REPO_NAME/git/refs/heads/$TMP_BRANCH" 2>/dev/null || true
  exit 1
fi

# ─── 4. DESCARGAR IPA ───
echo "📥 Descargando IPA..."
mkdir -p "$OUT_DIR"
gh run download --repo "$REPO_OWNER/$REPO_NAME" "$RUN_ID" -D "$OUT_DIR" 2>&1 | tail -3

IPA=$(find "$OUT_DIR" -name "*.ipa" | head -1)

# ─── 5. LIMPIAR RAMA TEMPORAL ───
echo "🧹 Limpiando rama temporal..."
gh api --method DELETE "repos/$REPO_OWNER/$REPO_NAME/git/refs/heads/$TMP_BRANCH" 2>/dev/null || true
cd "$REPO_DIR" && git checkout main 2>/dev/null || git checkout master 2>/dev/null || true
git branch -D "$TMP_BRANCH" 2>/dev/null || true
rm -rf app-source

# ─── RESULTADO ───
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "✅ IPA LISTO: $IPA"
echo "   Tamaño: $(du -h "$IPA" 2>/dev/null | cut -f1)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "📱 PARA INSTALAR EN TU IPHONE:"
echo "   1. AirDrop el .ipa a tu iPhone (o súbelo a iCloud/Drive)"
echo "   2. Abre SideStore → My Apps → + → selecciona el .ipa"
echo "      → SideStore lo re-firma con tu Apple ID (gratis) → 7 días auto-refresh"
echo "   3. O abre LiveContainer → + → Import → selecciona el .ipa"
echo ""
echo "👨 PARA COMPARTIR CON TU HERMANO:"
echo "   Pásale el .ipa → él instala SideStore con SU Apple ID → re-firma → listo"
echo ""
