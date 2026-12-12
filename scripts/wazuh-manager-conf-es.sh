#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Preparar el manager Wazuh antes de que se enrolen los agentes
# Crear los grupos, cargar sus configuraciones y reglas, validar los cambios
# y reiniciar el manager. Permitir volver a ejecutar el script sin duplicarlos.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Definir los colores usados en los mensajes del script
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
GRAY='\033[0;90m'
NC='\033[0m'

# ---------------------------------------------------------------------------
# Imprimir un título de sección con el color indicado
# ---------------------------------------------------------------------------

print_section() {
  local color="$1"
  local title="$2"
  echo ""
  echo -e "${color}-----------------------------------------------------${NC}"
  echo -e "${color}  ${title}${NC}"
  echo -e "${color}-----------------------------------------------------${NC}"
}

# ---------------------------------------------------------------------------
# Detener la ejecución ante errores o variables sin definir
# ---------------------------------------------------------------------------
set -eu

# ---------------------------------------------------------------------------
# Leer las credenciales, las opciones de TLS y las rutas de despliegue
# ---------------------------------------------------------------------------
API="${WAZUH_API_URL:-https://wazuh.manager:55000}"
USER="${WAZUH_API_USER:-wazuh-wui}"
PASS="${WAZUH_API_PASSWORD:?WAZUH_API_PASSWORD must be set in .env}"
INSECURE="${WAZUH_API_INSECURE:-0}"

# ---------------------------------------------------------------------------
# Definir las rutas del host y ajustarlas si el despliegue usa otras ubicaciones
# ---------------------------------------------------------------------------
DATABUS_PATH="${DATABUS_PATH:-/home/databus}"
INFOBUS_PATH="${INFOBUS_PATH:-/home/infobus}"
WAZUH_PATH="${WAZUH_PATH:-/home/wazuh}"
ZABBIX_PATH="${ZABBIX_PATH:-/home/zabbix}"

AGENT_GROUPS="databus infobus monitoring"

# ---------------------------------------------------------------------------
# Registrar un mensaje informativo en la salida estándar
# ---------------------------------------------------------------------------
log()  { echo "[INFO] $*"; }
# ---------------------------------------------------------------------------
# Mostrar una advertencia en la salida de error
# ---------------------------------------------------------------------------
warn() { echo "[WARN] $*" >&2; }
# ---------------------------------------------------------------------------
# Mostrar un error y finalizar el script
# ---------------------------------------------------------------------------
error()  { echo "[ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Verificar las dependencias necesarias para consultar la API
# ---------------------------------------------------------------------------
command -v curl >/dev/null 2>&1 || { apk add --no-cache curl >/dev/null 2>&1 || error "falta curl"; }
command -v jq   >/dev/null 2>&1 || { apk add --no-cache jq   >/dev/null 2>&1 || error "falta jq"; }

CURL_TLS=""

if [ "$INSECURE" = "1" ]; then
    warn "(WAZUH_API_INSECURE=1). Aceptable solo en red interna."
    CURL_TLS="-k"
else
    error "Defina WAZUH_API_INSECURE=1 de forma explícita."
fi

# ---------------------------------------------------------------------------
# Obtener y renovar el token de autenticación de la API antes de que expire
# El JWT tiene una vigencia de 900 segundos, por lo que renovarlo antes del
# reinicio evita usar un token vencido.
# ---------------------------------------------------------------------------
try_authenticate() {
    TOKEN=$(curl -s $CURL_TLS -u "${USER}:${PASS}" \
            -X POST "${API}/security/user/authenticate?raw=true" 2>/dev/null) || return 1
    case "$TOKEN" in
        ey*) return 0 ;;
        *)   return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Exigir que la API acepte las credenciales configuradas
# ---------------------------------------------------------------------------
authenticate() {
    try_authenticate || error "credenciales rechazadas por la API (usuario ${USER})"
}

# ---------------------------------------------------------------------------
# Esperar hasta que la API permita autenticarse o se agoten los reintentos
# ---------------------------------------------------------------------------
wait_for_api() {
    i=0
    until try_authenticate; do
        i=$((i + 1))
        [ "$i" -ge 36 ] && error "la API no acepto credenciales en 180 s"
        sleep 5
    done
}

# ---------------------------------------------------------------------------
# Enviar una solicitud a la API con el método, la ruta y el cuerpo indicados
# ---------------------------------------------------------------------------
api() {
    _m="$1"; _p="$2"; _ct="${3:-}"; _b="${4:-}"
    if [ -n "$_ct" ]; then
        curl -s $CURL_TLS -X "$_m" "${API}${_p}" \
             -H "Authorization: Bearer ${TOKEN}" \
             -H "Content-Type: ${_ct}" \
             --data-binary "$_b"
    else
        curl -s $CURL_TLS -X "$_m" "${API}${_p}" \
             -H "Authorization: Bearer ${TOKEN}"
    fi
}

# ---------------------------------------------------------------------------
# Validar la respuesta y detenerse ante errores no tolerados
# ---------------------------------------------------------------------------
check() {
    _resp="$1"; _what="$2"
    if echo "$_resp" | jq -e '.title? // (.error? | select(. != 0))' >/dev/null 2>&1; then
        warn "respuesta: $_resp"
        error "${_what}: la API rechazó la operación"
    fi
    log "  ${_what}: ok"
}

log "Esperando la API en ${API} ..."
wait_for_api
log "API disponible. Autenticado como ${USER}."

# ---------------------------------------------------------------------------
# Crear los grupos de agentes si todavía no existen
# ---------------------------------------------------------------------------
log "Creando grupos ..."
for g in $AGENT_GROUPS; do
    if api GET "/groups?groups_list=${g}" \
         | jq -e --arg g "$g" '.data.affected_items[]? | select(.name == $g)' >/dev/null 2>&1; then
        log "  grupo ${g}: ya existe"
    else
        r=$(api POST "/groups" "application/json" "{\"group_id\":\"${g}\"}")
        check "$r" "grupo ${g}"
    fi
done

# ---------------------------------------------------------------------------
# Configurar la recopilación de logs y la integridad del grupo databus
# ---------------------------------------------------------------------------
# Excluir las diferencias de los archivos de entorno para evitar que sus
# contenidos sensibles aparezcan en las alertas de integridad.
# ---------------------------------------------------------------------------
log "Subiendo agent.conf del grupo databus ..."
AGENT_CONF_DATABUS=$(cat <<XML
<agent_config>

  <!-- SSH (sshd) con IP de origen: las reglas 5712, 5720 y 5763 y su
       respuesta activa tambien protegen este host. -->
  <localfile>
    <log_format>syslog</log_format>
    <location>/var/log/auth.log</location>
  </localfile>

  <localfile>
    <log_format>json</log_format>
    <location>/var/lib/docker/containers/*/*-json.log</location>
  </localfile>

  <!-- Access log de Traefik: una línea JSON por petición, con la IP del cliente (ClientHost). -->
  <localfile>
    <log_format>json</log_format>
    <location>/home/traefik/logs/access.log</location>
  </localfile>

  <syscheck>
    <disabled>no</disabled>
    <scan_on_start>yes</scan_on_start>

    <directories check_all="yes" realtime="yes">${DATABUS_PATH}</directories>
    <directories check_all="yes" realtime="yes">/var/lib/docker/volumes/databus_feed_files/_data</directories>

    <nodiff>${DATABUS_PATH}/.env</nodiff>
    <nodiff>${DATABUS_PATH}/.env.prod</nodiff>
    <ignore>${DATABUS_PATH}/.git</ignore>
    <ignore type="sregex">\\.log\$|\\.tmp\$|/__pycache__/</ignore>
  </syscheck>

</agent_config>
XML
)
r=$(api PUT "/groups/databus/configuration" "application/xml" "$AGENT_CONF_DATABUS")
check "$r" "agent.conf de databus"

# ---------------------------------------------------------------------------
# Configurar la recopilación de logs y la integridad del grupo infobus
# ---------------------------------------------------------------------------
log "Subiendo agent.conf del grupo infobus ..."
AGENT_CONF_INFOBUS=$(cat <<XML
<agent_config>

  <!-- SSH (sshd) con IP de origen: las reglas 5712, 5720 y 5763 y su
       respuesta activa tambien protegen este host. -->
  <localfile>
    <log_format>syslog</log_format>
    <location>/var/log/auth.log</location>
  </localfile>

  <localfile>
    <log_format>json</log_format>
    <location>/var/lib/docker/containers/*/*-json.log</location>
  </localfile>

  <!-- Access log de Traefik: una línea JSON por petición, con la IP del cliente (ClientHost). -->
  <localfile>
    <log_format>json</log_format>
    <location>/home/traefik/logs/access.log</location>
  </localfile>

  <syscheck>
    <disabled>no</disabled>
    <scan_on_start>yes</scan_on_start>

    <directories check_all="yes" realtime="yes">${INFOBUS_PATH}</directories>

    <nodiff>${INFOBUS_PATH}/.env</nodiff>
    <nodiff>${INFOBUS_PATH}/.env.prod</nodiff>

    <ignore>${INFOBUS_PATH}/.git</ignore>
    <ignore type="sregex">\\.log\$|\\.tmp\$|/__pycache__/</ignore>
  </syscheck>

</agent_config>
XML
)
r=$(api PUT "/groups/infobus/configuration" "application/xml" "$AGENT_CONF_INFOBUS")
check "$r" "agent.conf de infobus"

# ---------------------------------------------------------------------------
# Configurar la recopilación de logs y la integridad del grupo monitoring
# ---------------------------------------------------------------------------
# auth.log (SSH con IP de origen) alimenta la respuesta activa en este host,
# igual que en los grupos databus e infobus.
# ---------------------------------------------------------------------------
log "Subiendo agent.conf del grupo monitoring ..."
AGENT_CONF_MONITORING=$(cat <<XML
<agent_config>

  <!-- SSH (sshd) con IP de origen: las reglas 5712, 5720 y 5763 y su
       respuesta activa protegen este host. -->
  <localfile>
    <log_format>syslog</log_format>
    <location>/var/log/auth.log</location>
  </localfile>

  <localfile>
    <log_format>json</log_format>
    <location>/var/lib/docker/containers/*/*-json.log</location>
  </localfile>

  <!-- Access log de Traefik: una línea JSON por petición, con la IP del cliente (ClientHost). -->
  <localfile>
    <log_format>json</log_format>
    <location>/home/traefik/logs/access.log</location>
  </localfile>

  <!-- Integridad de la configuracion del propio sistema de monitoreo.
       Los .env de ambos stacks concentran todas las credenciales. -->
  <syscheck>
    <disabled>no</disabled>
    <scan_on_start>yes</scan_on_start>

    <directories check_all="yes" realtime="yes">${WAZUH_PATH}</directories>
    <directories check_all="yes" realtime="yes">${ZABBIX_PATH}</directories>

    <nodiff>${WAZUH_PATH}/.env</nodiff>
    <nodiff>${ZABBIX_PATH}/.env</nodiff>
    <nodiff>${WAZUH_PATH}/config/wazuh_cluster/authd.pass</nodiff>

    <ignore>${WAZUH_PATH}/.git</ignore>
    <ignore>${ZABBIX_PATH}/.git</ignore>
    <ignore>${WAZUH_PATH}/config/wazuh_indexer_ssl_certs</ignore>
    <ignore type="sregex">\\.log\$|\\.tmp\$|/__pycache__/</ignore>
  </syscheck>

</agent_config>
XML
)
r=$(api PUT "/groups/monitoring/configuration" "application/xml" "$AGENT_CONF_MONITORING")
check "$r" "agent.conf de monitoring"

# ---------------------------------------------------------------------------
# Cargar las reglas propias del proyecto dentro del rango reservado
# ---------------------------------------------------------------------------
log "Subiendo local_rules.xml ..."
LOCAL_RULES=$(cat <<'XML'
<group name="simovilab,">

  <!-- Reglas del TFG - monitoreo de databus/infobus (simovilab, UCR).
       Cada regla corresponde a un hallazgo documentado en 7.3.1.
       Rango reservado para reglas propias: 100000+. -->

  <rule id="100100" level="0">
    <decoded_as>json</decoded_as>
    <field name="stream">stdout|stderr</field>
    <description>Linea de log de contenedor Docker</description>
  </rule>

  <!-- R1: fallo de importacion del GTFS (H11) -->
  <rule id="100101" level="10">
    <if_sid>100100</if_sid>
    <field name="log">GTFS Schedule bootstrap failed|Import failed for provider|IntegrityError</field>
    <description>databus: fallo al importar el GTFS Schedule</description>
    <group>gtfs_integrity,</group>
  </rule>

  <!-- R2: host HTTP rechazado (H12) -->
  <rule id="100102" level="8">
    <if_sid>100100</if_sid>
    <field name="log">DisallowedHost|Invalid HTTP_HOST header</field>
    <description>Peticion rechazada por ALLOWED_HOSTS</description>
    <group>recon,</group>
  </rule>

  <rule id="100103" level="12" frequency="8" timeframe="120">
    <if_matched_sid>100102</if_matched_sid>
    <description>Barrido de nombres de host, 8 rechazos en 120 s</description>
    <group>recon,</group>
  </rule>

  <!-- R3: error 5xx de la aplicacion -->
  <rule id="100104" level="7">
    <if_sid>100100</if_sid>
    <field name="log">Internal Server Error:</field>
    <description>Respuesta 5xx de Django</description>
  </rule>

  <!-- R4: enumeracion de rutas -->
  <rule id="100105" level="3">
    <if_sid>100100</if_sid>
    <field name="log">Not Found: </field>
    <description>404 en ruta inexistente</description>
  </rule>

  <rule id="100106" level="10" frequency="20" timeframe="60">
    <if_matched_sid>100105</if_matched_sid>
    <description>Rafaga de 404, enumeracion de rutas</description>
    <group>recon,</group>
  </rule>

  <!-- R5: autenticacion fallida en Redis -->
  <rule id="100107" level="9">
    <if_sid>100100</if_sid>
    <field name="log">WRONGPASS|NOAUTH</field>
    <description>Autenticacion fallida contra Redis</description>
    <group>authentication_failed,</group>
  </rule>

  <!-- R6: reintento infinito en el flujo de eventos (H9, infobus) -->
   <rule id="100108" level="3">
    <if_sid>100100</if_sid>
    <field name="log">Failed to process update event</field>
    <description>infobus: fallo al procesar un evento de actualizacion</description>
  </rule>

  <rule id="100110" level="7" frequency="5" timeframe="300">
    <if_matched_sid>100108</if_matched_sid>
    <description>infobus: evento reprocesado sin limite, sin dead-letter</description>
    <group>gtfs_integrity,</group>
  </rule>

  <!-- R7: codigo clonado desde la red en arranque (H15) -->
  <rule id="100109" level="6">
    <if_sid>100100</if_sid>
    <field name="log">Cloning gtfs-\w+ repository</field>
    <description>databus: codigo clonado desde GitHub en arranque en frio</description>
    <group>supply_chain,</group>
  </rule>

  <!-- R8: cambio en configuracion o secretos (databus/infobus: .env, compose.prod.yml; srv-gestion: .env, docker-compose.yml) -->
  <rule id="100120" level="12">
    <if_sid>550,553,554</if_sid>
    <field name="file">.env|compose.prod.yml|docker-compose.yml</field>
    <description>Cambio en configuracion o secretos del despliegue</description>
    <group>syscheck,</group>
  </rule>

  <!-- R9: cambio en el GTFS publicado -->
  <rule id="100121" level="10">
    <if_sid>550,553,554</if_sid>
    <field name="file">databus_feed_files</field>
    <description>databus: cambio en el GTFS Schedule publicado</description>
    <group>syscheck,gtfs_integrity,</group>
  </rule>

  <!-- R10: socket de Docker (riesgo aceptado) -->
  <rule id="100122" level="12">
    <if_sid>550,554</if_sid>
    <field name="file">docker.sock</field>
    <description>Cambio en el socket de Docker</description>
    <group>syscheck,</group>
  </rule>

   <!-- R11: eventos malformados enviados a la cola muerta (infobus) -->
  <rule id="100111" level="5">
    <if_sid>100100</if_sid>
    <field name="log">Invalid update event</field>
    <description>infobus: evento de actualizacion malformado, enviado a dead-letter</description>
  </rule>

  <rule id="100112" level="9" frequency="10" timeframe="600">
    <if_matched_sid>100111</if_matched_sid>
    <description>infobus: productor enviando eventos malformados de forma sostenida</description>
    <group>availability,</group>
  </rule>

  <!-- R12: access log de Traefik (JSON). La detección por ClientHost funciona con el
       decoder json incluido; el decoder local simovilab-traefik además copia
       ClientHost a srcip para que la respuesta activa pueda bloquear al cliente. -->
  <rule id="100130" level="0">
    <decoded_as>json</decoded_as>
    <field name="entryPointName">\.+</field>
    <field name="ClientHost">\.+</field>
    <description>Traefik: peticion en el access log</description>
  </rule>

  <rule id="100131" level="5">
    <if_sid>100130</if_sid>
    <field name="DownstreamStatus" type="pcre2">^40[13]$</field>
    <description>Traefik: acceso denegado ($(DownstreamStatus)) a $(RequestHost) desde $(ClientHost)</description>
    <group>web,access_denied,</group>
  </rule>

  <rule id="100132" level="10" frequency="20" timeframe="60">
    <if_matched_sid>100131</if_matched_sid>
    <same_field>ClientHost</same_field>
    <description>Traefik: fuerza bruta, 20 peticiones denegadas (401/403) en 60 s desde $(ClientHost)</description>
    <mitre><id>T1110</id></mitre>
    <group>web,authentication_failures,</group>
  </rule>

  <rule id="100133" level="3">
    <if_sid>100130</if_sid>
    <field name="DownstreamStatus" type="pcre2">^404$</field>
    <description>Traefik: 404 en $(RequestPath) desde $(ClientHost)</description>
  </rule>

  <rule id="100134" level="10" frequency="50" timeframe="60">
    <if_matched_sid>100133</if_matched_sid>
    <same_field>ClientHost</same_field>
    <different_field>RequestPath</different_field>
    <description>Traefik: barrido de rutas, 50 rutas inexistentes distintas en 60 s desde $(ClientHost)</description>
    <mitre><id>T1595</id></mitre>
    <group>web,recon,</group>
  </rule>

  <rule id="100135" level="10" frequency="3000" timeframe="30">
    <if_matched_sid>100130</if_matched_sid>
    <same_field>ClientHost</same_field>
    <description>Traefik: inundacion, 3000 peticiones en 30 s (100 por s) desde $(ClientHost)</description>
    <group>web,dos,</group>
  </rule>

  <!-- La misma ruta inexistente pedida una y otra vez, desde cualquier cliente:
       apunta a un cliente con una URL vieja o rota (una pantalla, una app, una
       sonda), no a un ataque. Solo alerta, sin respuesta activa. ignore=60
       deja como maximo una alerta por minuto mientras dure el problema; en ese
       minuto cada 404 sigue saliendo como 100133. -->
  <rule id="100136" level="7" frequency="50" timeframe="60" ignore="60">
    <if_matched_sid>100133</if_matched_sid>
    <same_field>RequestHost</same_field>
    <same_field>RequestPath</same_field>
    <description>Traefik: ruta inexistente pedida 50 veces en 60 s: $(RequestHost)$(RequestPath). Revisar por que la piden los clientes</description>
    <group>web,availability,</group>
  </rule>

  <!-- R13: ingreso al admin de Django (databus e infobus). Un ingreso fallido
       responde 200 (vuelve a mostrar el formulario) y uno correcto 302; Django
       no registra el fallo ni limita los intentos, asi que el access log de
       Traefik es la unica fuente. -->
  <rule id="100137" level="5">
    <if_sid>100130</if_sid>
    <field name="RequestMethod" type="pcre2">^POST$</field>
    <field name="RequestPath" type="pcre2">^/admin/login/</field>
    <field name="DownstreamStatus" type="pcre2">^200$</field>
    <description>Traefik: ingreso fallido al admin de Django en $(RequestHost) desde $(ClientHost)</description>
    <group>web,authentication_failed,</group>
  </rule>

  <rule id="100138" level="10" frequency="10" timeframe="120">
    <if_matched_sid>100137</if_matched_sid>
    <same_field>ClientHost</same_field>
    <description>Traefik: fuerza bruta al admin de Django, 10 ingresos fallidos en 120 s desde $(ClientHost)</description>
    <mitre><id>T1110</id></mitre>
    <group>web,authentication_failures,</group>
  </rule>

  <!-- R15: healthchecks. Docker corre cada healthcheck como un exec (cada 10-30 s por
       contenedor) y la regla de fabrica 87907 alerta con cada exec_start. Se callan solo
       los comandos exactos de healthcheck de los compose (databus, infobus, Wazuh,
       Zabbix, Traefik); cualquier otro comando, o un comando de healthcheck con algo agregado,
       sigue alertando, y la 87908 (shell) no se toca. Los signos menor que y mayor que van como \x3c y \x3e para
       que el XML siga siendo valido. Actualizar la lista cuando cambie un healthcheck. -->
  <rule id="100140" level="0">
    <if_sid>87907</if_sid>
    <field name="docker.Action" type="pcre2">^exec_start: (?:pg_isready -U \S+ -d \S+|rabbitmq-diagnostics status|mc ready local|traefik healthcheck --ping|/bin/sh -c (?:pg_isready -U \S+|redis-cli --no-auth-warning -a \$REDIS_PASSWORD ping \| grep PONG|timeout 5 bash -c 'cat \x3c /dev/null \x3e /dev/tcp/localhost/10051' \|\| exit 1|curl -sk -o /dev/null https://localhost:9200|curl -sk https://localhost:55000 \x3e /dev/null \|\| exit 1|curl -sk http://localhost:5601/api/status \x3e/dev/null \|\| exit 1|curl -sf -X POST http://localhost:8080/api_jsonrpc\.php \\\n-H "Content-Type: application/json" \\\n-d '\{"jsonrpc":"2\.0","method":"apiinfo\.version","params":\{\},"id":1\}' \|\| exit 1\n?))$</field>
    <description>Docker: healthcheck en el contenedor $(docker.Actor.Attributes.name)</description>
  </rule>
  <!-- R16: ingreso a la API de databus (POST /api/login/, lo usa la app de los
       operadores). Un ingreso fallido responde 400 ("Usuario o contraseña
       incorrectos") y uno correcto 200, asi que la regla 100131 (401/403) no lo
       ve. Django no registra el fallo ni limita los intentos: el access log de
       Traefik es la unica fuente, igual que en R13. Solo databus tiene este endpoint. -->
  <rule id="100141" level="5">
    <if_sid>100130</if_sid>
    <field name="RequestMethod" type="pcre2">^POST$</field>
    <field name="RequestPath" type="pcre2">^/api/login/</field>
    <field name="DownstreamStatus" type="pcre2">^400$</field>
    <description>Traefik: ingreso fallido a la API de databus en $(RequestHost) desde $(ClientHost)</description>
    <group>web,authentication_failed,</group>
  </rule>

  <rule id="100142" level="10" frequency="10" timeframe="120">
    <if_matched_sid>100141</if_matched_sid>
    <same_field>ClientHost</same_field>
    <description>Traefik: fuerza bruta al ingreso de la API de databus, 10 ingresos fallidos en 120 s desde $(ClientHost)</description>
    <mitre><id>T1110</id></mitre>
    <group>web,authentication_failures,</group>
  </rule>

  <!-- R14: reglas de fabrica 651 y 652 (bloqueo y desbloqueo de firewall-drop)
       con la IP bloqueada y la regla que disparo el bloqueo en el mensaje.
       Mismas condiciones y grupos que en 0015-ossec_rules.xml; solo cambia
       la descripcion. Probado con wazuh-logtest 4.14.5. -->
  <rule id="651" level="3" overwrite="yes">
    <if_sid>650</if_sid>
    <field name="parameters.program">firewall-drop</field>
    <field name="command">add</field>
    <description>Host bloqueado por firewall-drop: $(parameters.alert.data.srcip) (regla $(parameters.alert.rule.id))</description>
    <group>active_response,pci_dss_11.4,gpg13_4.13,gdpr_IV_35.7.d,nist_800_53_SI.4,tsc_CC6.1,tsc_CC6.8,tsc_CC7.2,tsc_CC7.3,tsc_CC7.4,</group>
  </rule>

  <rule id="652" level="3" overwrite="yes">
    <if_sid>650</if_sid>
    <field name="parameters.program">firewall-drop</field>
    <field name="command">delete</field>
    <description>Host desbloqueado por firewall-drop: $(parameters.alert.data.srcip) (regla $(parameters.alert.rule.id))</description>
    <group>active_response,pci_dss_11.4,gpg13_4.13,gdpr_IV_35.7.d,nist_800_53_SI.4,tsc_CC6.1,tsc_CC6.8,tsc_CC7.2,tsc_CC7.3,tsc_CC7.4,</group>
  </rule>

</group>
XML
)
#r=$(api PUT "/rules/files/local_rules.xml?overwrite=true" "application/octet-stream" "$LOCAL_RULES")
printf '%s\n' "$LOCAL_RULES" > /tmp/local_rules.xml
r=$(curl -s $CURL_TLS -X PUT "${API}/rules/files/local_rules.xml?overwrite=true" \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Content-Type: application/octet-stream" \
      --data-binary @/tmp/local_rules.xml)

check "$r" "local_rules.xml"


# ---------------------------------------------------------------------------
# Cargar los decoders propios del proyecto
# ---------------------------------------------------------------------------
log "Subiendo local_decoder.xml ..."
LOCAL_DECODER=$(cat <<'XML'
<!-- simovilab: decoders locales.
     Access log de Traefik (JSON, una línea por petición). Dos decoders hermanos (mismo nombre
     y mismo padre): un hijo de json reemplaza los campos del padre, así que el primer hermano
     vuelve a extraer todos los campos del JSON (ClientHost, DownstreamStatus, RequestPath...)
     y el segundo copia ClientHost a srcip, el campo que usa firewall-drop para bloquear.
     Comprobado con wazuh-logtest 4.14.5. -->
<decoder name="simovilab-traefik">
  <parent>json</parent>
  <prematch>"entryPointName":</prematch>
  <plugin_decoder>JSON_Decoder</plugin_decoder>
</decoder>

<decoder name="simovilab-traefik">
  <parent>json</parent>
  <regex type="pcre2">"ClientHost":"([^"]+)"</regex>
  <order>srcip</order>
</decoder>

<!-- Todos los demás eventos JSON: escucha de Docker (reglas 87900-87959), registros de
     contenedores (regla 100100 y sus hijas) y el resto. Cuando json tiene hijos, Wazuh solo
     extrae los campos de un evento JSON por medio de un hijo que coincida: sin este decoder
     esos eventos quedan con el nombre json pero sin campos, y ninguna regla salta. No tiene
     prematch, así que tiene que ir de último: toma todo evento JSON que no sea de Traefik. -->
<decoder name="simovilab-json">
  <parent>json</parent>
  <plugin_decoder>JSON_Decoder</plugin_decoder>
</decoder>
XML
)
printf '%s\n' "$LOCAL_DECODER" > /tmp/local_decoder.xml
r=$(curl -s $CURL_TLS -X PUT "${API}/decoders/files/local_decoder.xml?overwrite=true" \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Content-Type: application/octet-stream" \
      --data-binary @/tmp/local_decoder.xml)

check "$r" "local_decoder.xml"

# ---------------------------------------------------------------------------
# Validar la configuración antes de reiniciar el manager
# ---------------------------------------------------------------------------
log "Validando la configuración del manager ..."
status=""
i=0
while [ "$i" -lt 6 ]; do
    r=$(api GET "/manager/configuration/validation")
    status=$(echo "$r" | jq -r '(.data.affected_items[0].status // .data.status // "unknown")' 2>/dev/null)
    [ "$status" = "OK" ] && break
    i=$((i + 1))
    warn "validacion intento ${i}/6: status=${status:-vacio}"
    sleep 5
done

if [ "$status" != "OK" ]; then
    warn "respuesta: $r"
    echo "$r" | jq -r '.data.affected_items[0].details[]? // empty' >&2 || true
    error "la configuración no valida (status=${status:-vacio}); NO se reinicia el manager"
fi
log "  configuración válida."
# ---------------------------------------------------------------------------
# Renovar el token y reiniciar el manager
# ---------------------------------------------------------------------------
# Reautenticar antes del reinicio para evitar usar un JWT que haya expirado.
# ---------------------------------------------------------------------------
authenticate
log "Reiniciando el manager ..."
r=$(api PUT "/manager/restart")
check "$r" "reinicio del manager"

sleep 10
wait_for_api
log "API lista tras el reinicio."

# ---------------------------------------------------------------------------
# Mostrar el resumen de grupos y las instrucciones de enrolamiento
# ---------------------------------------------------------------------------

log "Grupos existentes:"
api GET "/groups" | jq -r '.data.affected_items[] | "  - \(.name) (agentes: \(.count))"'

log "Listo. El manager acepta registros; los agentes pueden enrolarse con:"
log "  srv-databus -> grupo 'databus'   srv-infobus -> grupo 'infobus'   srv-gestion -> grupo 'monitoring'"
exit 0