extends Node
## Multijugador «Países rivales» por IP directa (ENet). Sin servidor propio: un jugador es el anfitrión, abre el
## puerto solo (UPnP) y los demás se conectan a su IP.
##
## Quién manda en qué:
##   · cada ordenador simula SU país (su gabinete, sus eventos, su Congreso...);
##   · el anfitrión lleva el reloj del mundo (todos avanzan al mismo día), la velocidad y los precios del mercado;
##   · lo que un jugador hace a otro (mensajes, tratados, sanciones, embargos, cortes de suministro) viaja como
##     una «acción» y lo aplica el ordenador que la recibe.
## Los países que no lleva nadie siguen siendo de la IA, como en la partida normal.
##
## Reloj: abrir una ventana (un documento, el ordenador...) ya no para el tiempo: marca al jugador como ocupado.
## Si alguien está ocupado, el mundo va al 25 %; si lo están todos, se para. La pausa la puede poner cualquiera.

signal sala_cambiada
signal estado(texto: String)
signal empezar_partida(opts: Dictionary)
signal mensaje(de_pais: String, texto: String)
## Algo ha pasado en la mesa de negociación con otro jugador (propuesta, acepta, rechaza...)
signal nego(de_pais: String, tipo: String)

const PUERTO := 24570
const MAX_JUGADORES := 7
const W := preload("res://scripts/data/world_data.gd")
const PD := preload("res://scripts/data/paises_data.gd")
const R := preload("res://scripts/data/recursos_data.gd")

## "off", "anfitrion" o "invitado"
var modo := "off"
var en_juego := false
## Lo que este jugador elige en la sala
var yo := {"name": "", "pais": "valdoria", "party": "MP", "look": {}}
## peer_id -> {"name", "pais", "party", "look"}
var jugadores := {}
## Lo que elige el anfitrión para todos
var config := {"difficulty": 1, "years": 2, "mode": "clasico"}
var dia_mundo := 0
var velocidad := 0
## peer_id -> ocupado (con una ventana abierta)
var ocupados := {}
## país -> final de quien lo llevaba (los que ya han caído)
var resultados := {}
## Mensajes de la partida: [{"pais", "texto", "dia", "mio"}]
var chat := []
## Recurso que cortamos nosotros a cada país (para poder reabrirlo)
var cortes_propios := {}
var ip_publica := ""
var upnp_ok := false
## Partida en curso (para guardarla, reanudarla y volver a entrar): id, y quién falta (país -> datos del jugador)
var partida_id := ""
var ausentes := {}
## Partida guardada que el anfitrión está reanudando (sus datos de sala) o {}
var reanudando := {}
## Código de invitación de este ordenador (el de la partida, o el de respuesta del invitado)
var codigo_propio := ""
## A qué anfitrión se conectó este invitado (IP o código), para poder volver
var direccion := ""

signal codigo_listo(codigo: String)
signal reanudar_partida

const PREFIJO := "DESP-"
## Servidores STUN públicos: solo dicen a cada ordenador cuál es su dirección vista desde internet
const STUN := [["stun.l.google.com", 19302], ["stun.cloudflare.com", 3478], ["stun1.l.google.com", 19302]]
var _objetivo := {}
var _reintentar_hasta := 0

var _acc := 0.0
var _ocupado_enviado := false
var _desde_red := false
var _upnp: UPNP
var _hilo: Thread
var _puerto := PUERTO


func activo() -> bool:
	return modo != "off"


func en_partida() -> bool:
	return modo != "off" and en_juego


func anfitrion() -> bool:
	return modo == "anfitrion"


func mi_id() -> int:
	return multiplayer.get_unique_id() if activo() else 1


## ¿Lleva ese país otro jugador (que siga en el poder)?
func es_humano(c: String) -> bool:
	if not en_partida() or c == "":
		return false
	for id in jugadores.keys():
		if int(id) != mi_id() and String(jugadores[id]["pais"]) == c and not resultados.has(c):
			return true
	return false


func peer_de(c: String) -> int:
	for id in jugadores.keys():
		if String(jugadores[id]["pais"]) == c:
			return int(id)
	return 0


func nombre_de(c: String) -> String:
	var id := peer_de(c)
	return String(jugadores[id]["name"]) if id != 0 else c


## Las IP de este ordenador en la red de casa (o en Tailscale / ZeroTier)
func ips_locales() -> Array:
	var out := []
	for a in IP.get_local_addresses():
		var s := String(a)
		if s.count(".") == 3 and not s.begins_with("127.") and not s.begins_with("169.254."):
			out.append(s)
	return out


# ------------------------------------------------------------------ conexión

## Crea la partida. con_codigo: antes de abrir el puerto pregunta a un servidor STUN la dirección pública, para el
## código de invitación (así se puede entrar aunque el router no deje abrir puertos)
func crear(puerto := PUERTO, con_upnp := true, con_codigo := true) -> int:
	salir()
	if con_codigo:
		estado.emit("Preparando el código de invitación...")
		var pub: Dictionary = await direccion_publica(puerto)
		codigo_propio = _codificar({"i": pub.get("ip", ""), "p": int(pub.get("port", puerto)), "l": ips_locales(), "lp": puerto, "n": String(yo.get("name", ""))})
		if pub.has("ip"):
			ip_publica = String(pub["ip"])
	var peer := ENetMultiplayerPeer.new()
	var err := peer.create_server(puerto, MAX_JUGADORES)
	if err != OK:
		estado.emit("No se ha podido abrir la partida en el puerto %d (¿ya hay otra abierta?)." % puerto)
		return err
	multiplayer.multiplayer_peer = peer
	modo = "anfitrion"
	_puerto = puerto
	jugadores = {1: yo.duplicate(true)}
	_conectar_senales()
	estado.emit("Partida creada. Abriendo el puerto %d en el router..." % puerto if con_upnp else "Partida creada en el puerto %d." % puerto)
	if con_upnp:
		_hilo = Thread.new()
		_hilo.start(_abrir_puerto.bind(puerto))
	if codigo_propio != "":
		codigo_listo.emit(codigo_propio)
	sala_cambiada.emit()
	return OK


## Unirse con la IP del anfitrión o con su código de invitación
func unirse(texto: String, puerto := PUERTO) -> int:
	salir()
	texto = texto.strip_edges()
	direccion = texto
	var cod := _decodificar(texto)
	if cod.is_empty():
		var ip := texto
		if ":" in texto:
			ip = texto.get_slice(":", 0)
			puerto = int(texto.get_slice(":", 1))
		_objetivo = {"ip": ip, "port": puerto, "lp": 0}
		_reintentar_hasta = 0
		estado.emit("Conectando con %s:%d..." % [ip, puerto])
		return _intentar()
	# con código: nuestra dirección pública (para el código de respuesta) y, mientras, a intentar entrar
	var lp := randi_range(24600, 24690)
	estado.emit("Preparando su código de respuesta...")
	var pub: Dictionary = await direccion_publica(lp)
	codigo_propio = _codificar({"i": pub.get("ip", ""), "p": int(pub.get("port", lp)), "l": ips_locales(), "lp": lp, "n": String(yo.get("name", ""))})
	codigo_listo.emit(codigo_propio)
	# en la misma red (la misma IP pública, o sin internet), mejor por la red de casa
	var misma_red := String(cod.get("i", "")) == "" or String(cod.get("i", "")) == String(pub.get("ip", "-"))
	var locales: Array = cod.get("l", [])
	if misma_red and not locales.is_empty():
		_objetivo = {"ip": String(locales[0]), "port": int(cod.get("lp", PUERTO)), "lp": lp}
	else:
		_objetivo = {"ip": String(cod.get("i", "")), "port": int(cod.get("p", PUERTO)), "lp": lp}
	# dos minutos para que el anfitrión pegue nuestro código (si su router no deja entrar sin él)
	_reintentar_hasta = Time.get_ticks_msec() + 120000
	estado.emit("Envíe su código de respuesta al anfitrión (botón Copiar). Mientras, intentando entrar en la partida de %s..." % String(cod.get("n", "el anfitrión")))
	return _intentar()


func _intentar() -> int:
	if multiplayer.multiplayer_peer != null and multiplayer.multiplayer_peer is ENetMultiplayerPeer:
		multiplayer.multiplayer_peer.close()
	var peer := ENetMultiplayerPeer.new()
	var err := peer.create_client(String(_objetivo["ip"]), int(_objetivo["port"]), 0, 0, 0, int(_objetivo.get("lp", 0)))
	if err != OK:
		estado.emit("No se ha podido conectar con %s." % _objetivo["ip"])
		return err
	multiplayer.multiplayer_peer = peer
	modo = "invitado"
	_puerto = int(_objetivo["port"])
	_conectar_senales()
	return OK


## El anfitrión pega el código de respuesta de un jugador: le «abre paso» enviándole paquetes desde el puerto de
## la partida, para que el router deje entrar los suyos
func admitir(codigo: String) -> bool:
	var cod := _decodificar(codigo)
	if cod.is_empty() or not anfitrion() or not (multiplayer.multiplayer_peer is ENetMultiplayerPeer):
		estado.emit("Ese código no es válido.")
		return false
	var destinos := []
	if String(cod.get("i", "")) != "":
		destinos.append([String(cod["i"]), int(cod.get("p", 0))])
	for l in cod.get("l", []):
		destinos.append([String(l), int(cod.get("lp", 0))])
	estado.emit("Abriendo paso a %s..." % String(cod.get("n", "el jugador")))
	_perforar(destinos)
	return true


func _perforar(destinos: Array) -> void:
	var fin := Time.get_ticks_msec() + 25000
	while Time.get_ticks_msec() < fin and anfitrion() and multiplayer.multiplayer_peer is ENetMultiplayerPeer:
		var host: ENetConnection = (multiplayer.multiplayer_peer as ENetMultiplayerPeer).host
		if host == null:
			return
		for d in destinos:
			if int(d[1]) > 0:
				host.socket_send(String(d[0]), int(d[1]), PackedByteArray([0x44, 0x45, 0x53, 0x50]))
		await get_tree().create_timer(0.25).timeout


# ------------------------------------------------------------------ códigos de invitación (STUN)

func _codificar(d: Dictionary) -> String:
	return PREFIJO + Marshalls.utf8_to_base64(JSON.stringify(d)).replace("=", "").replace("+", "-").replace("/", "_")


func _decodificar(t: String) -> Dictionary:
	var s := t.strip_edges()
	if not s.begins_with(PREFIJO):
		return {}
	s = s.substr(PREFIJO.length()).replace("-", "+").replace("_", "/")
	while s.length() % 4 != 0:
		s += "="
	var j = JSON.parse_string(Marshalls.base64_to_utf8(s))
	return j if j is Dictionary else {}


## Pregunta a un servidor STUN cómo se ve este ordenador desde internet (IP y puerto públicos) desde ese puerto.
## Devuelve {"ip", "port"} o {} si no hay respuesta.
func direccion_publica(puerto_local: int) -> Dictionary:
	var udp := PacketPeerUDP.new()
	if udp.bind(puerto_local) != OK:
		return {}
	var tid := PackedByteArray()
	tid.resize(12)
	for i in 12:
		tid[i] = randi() % 256
	var req := PackedByteArray([0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42]) + tid
	var res := {}
	for s in STUN:
		var ip := IP.resolve_hostname(String(s[0]), IP.TYPE_IPV4)
		if ip == "":
			continue
		udp.set_dest_address(ip, int(s[1]))
		for _intento in 3:
			udp.put_packet(req)
			var t0 := Time.get_ticks_msec()
			while Time.get_ticks_msec() - t0 < 600 and res.is_empty():
				await get_tree().process_frame
				while udp.get_available_packet_count() > 0:
					var r := _leer_stun(udp.get_packet(), tid)
					if not r.is_empty():
						res = r
			if not res.is_empty():
				break
		if not res.is_empty():
			break
	udp.close()
	return res


## Respuesta STUN (RFC 5389): busca XOR-MAPPED-ADDRESS (o MAPPED-ADDRESS) con IPv4
static func _leer_stun(pk: PackedByteArray, tid: PackedByteArray) -> Dictionary:
	if pk.size() < 20 or pk[0] != 0x01 or pk[1] != 0x01 or pk.slice(8, 20) != tid:
		return {}
	var i := 20
	while i + 4 <= pk.size():
		var tipo := (pk[i] << 8) | pk[i + 1]
		var lon := (pk[i + 2] << 8) | pk[i + 3]
		var v := pk.slice(i + 4, i + 4 + lon)
		if (tipo == 0x0020 or tipo == 0x0001) and v.size() >= 8 and v[1] == 0x01:
			var port := (v[2] << 8) | v[3]
			var ip := [v[4], v[5], v[6], v[7]]
			if tipo == 0x0020:
				port ^= 0x2112
				ip = [v[4] ^ 0x21, v[5] ^ 0x12, v[6] ^ 0xA4, v[7] ^ 0x42]
			return {"ip": "%d.%d.%d.%d" % ip, "port": port}
		i += 4 + lon + ((4 - lon % 4) % 4)
	return {}


## conservar_archivo: si se cae la conexión a mitad de partida, se sigue guardando en el archivo de la partida en
## línea (para poder volver a ella), no en el de la partida normal
func salir(conservar_archivo := false) -> void:
	if _hilo != null and _hilo.is_started():
		_hilo.wait_to_finish()
	_hilo = null
	if _upnp != null and upnp_ok:
		_upnp.delete_port_mapping(_puerto, "UDP")
	_upnp = null
	upnp_ok = false
	if multiplayer.multiplayer_peer != null and activo():
		multiplayer.multiplayer_peer.close()
	multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
	modo = "off"
	en_juego = false
	# la partida normal vuelve a su archivo de siempre
	if GS.save_path.begins_with("user://enlinea_") and not conservar_archivo:
		GS.save_path = GS.SAVE_PATH
	partida_id = ""
	ausentes = {}
	reanudando = {}
	_reintentar_hasta = 0
	codigo_propio = ""
	jugadores = {}
	ocupados = {}
	resultados = {}
	chat = []
	cortes_propios = {}
	_acc = 0.0


func _conectar_senales() -> void:
	for pair in [[multiplayer.peer_connected, _al_entrar], [multiplayer.peer_disconnected, _al_salir],
			[multiplayer.connected_to_server, _conectado], [multiplayer.connection_failed, _fallo],
			[multiplayer.server_disconnected, _anfitrion_perdido]]:
		var sig: Signal = pair[0]
		if not sig.is_connected(pair[1]):
			sig.connect(pair[1])


## UPnP en otro hilo (puede tardar unos segundos): pide al router que abra el puerto
func _abrir_puerto(puerto: int) -> void:
	var u := UPNP.new()
	var res := {"ok": false, "ip": ""}
	if u.discover(2000, 2, "InternetGatewayDevice") == UPNP.UPNP_RESULT_SUCCESS and u.get_gateway() != null and u.get_gateway().is_valid_gateway():
		res["ip"] = u.query_external_address()
		res["ok"] = u.add_port_mapping(puerto, puerto, "El Despacho", "UDP", 0) == UPNP.UPNP_RESULT_SUCCESS
	call_deferred("_puerto_listo", res, u)


func _puerto_listo(res: Dictionary, u: UPNP) -> void:
	if _hilo != null and _hilo.is_started():
		_hilo.wait_to_finish()
	_hilo = null
	if modo != "anfitrion":
		return
	_upnp = u
	upnp_ok = bool(res["ok"])
	ip_publica = String(res["ip"])
	if upnp_ok:
		estado.emit("Puerto %d abierto automáticamente. Su IP pública: %s · Désela a sus amigos." % [_puerto, ip_publica])
	else:
		estado.emit("El router no deja abrir el puerto solo. En la misma red: %s. Desde fuera: abra a mano el puerto %d (UDP) o usen Tailscale, ZeroTier o Radmin VPN." % [", ".join(ips_locales()), _puerto])
	sala_cambiada.emit()


func _al_entrar(_id: int) -> void:
	pass


func _al_salir(id: int) -> void:
	if not anfitrion():
		return
	var c := String(jugadores.get(id, {}).get("pais", ""))
	if en_juego and c != "":
		# puede volver: mientras, su país lo lleva la IA
		ausentes[c] = jugadores[id].duplicate(true)
	jugadores.erase(id)
	ocupados.erase(id)
	if en_juego and c != "":
		_se_fue.rpc(c)
	else:
		_sala.rpc(jugadores, config)


func _conectado() -> void:
	_reintentar_hasta = 0
	estado.emit("Conectado. Esperando al anfitrión...")
	var datos := yo.duplicate(true)
	# las partidas en línea guardadas en este ordenador (id -> país), para reanudar o volver a entrar
	datos["guardadas"] = {}
	for m in partidas_guardadas():
		var gid := String(m["id"])
		if not datos["guardadas"].has(gid):
			datos["guardadas"][gid] = []
		datos["guardadas"][gid].append(String(m["mi_pais"]))
	_hola.rpc_id(1, datos)


func _fallo() -> void:
	# con código de invitación se reintenta: el anfitrión puede tardar en pegar el nuestro
	if _reintentar_hasta > Time.get_ticks_msec():
		await get_tree().create_timer(1.0).timeout
		if _reintentar_hasta > Time.get_ticks_msec() and modo == "invitado":
			_intentar()
			return
	estado.emit("No se ha podido conectar. Compruebe la IP o el código, y que el anfitrión haya pegado su código de respuesta (o abierto el puerto).")
	salir()


func _anfitrion_perdido() -> void:
	var jugando := en_juego
	salir(jugando)
	if jugando:
		GS.toast.emit("Se ha perdido la conexión con el anfitrión. La partida está en pausa: puede seguir en solitario (▶) o volver desde Partida en línea → Partidas guardadas.", "warn", "alerta")
		GS.set_speed(0)
	else:
		estado.emit("El anfitrión ha cerrado la partida.")
	sala_cambiada.emit()


# ------------------------------------------------------------------ sala de espera

## Cambia lo que elige este jugador (nombre, país, partido)
func cambiar_yo(datos: Dictionary) -> void:
	for k in datos.keys():
		yo[k] = datos[k]
	if anfitrion():
		_aplicar_cambio(1, yo)
	elif activo():
		_cambio.rpc_id(1, yo)


func _aplicar_cambio(id: int, datos: Dictionary) -> void:
	var pais := String(datos.get("pais", "valdoria"))
	for otro in jugadores.keys():
		if int(otro) != id and String(jugadores[otro]["pais"]) == pais:
			var aviso := "%s ya lo lleva %s. Elija otro país." % [PD.PAISES[pais]["name"], jugadores[otro]["name"]]
			if id == 1:
				estado.emit(aviso)
				yo["pais"] = String(jugadores.get(1, yo)["pais"])
			else:
				_aviso.rpc_id(id, aviso)
			pais = String(jugadores.get(id, {}).get("pais", _pais_libre(id)))
			break
	jugadores[id] = {"name": String(datos.get("name", "Jugador")), "pais": pais, "party": String(datos.get("party", "MP")), "look": datos.get("look", {})}
	_sala.rpc(jugadores, config)


func _pais_libre(id: int) -> String:
	for p in PD.ORDEN:
		var libre := true
		for otro in jugadores.keys():
			if int(otro) != id and String(jugadores[otro]["pais"]) == p:
				libre = false
		if libre:
			return p
	return "valdoria"


func cambiar_config(c: Dictionary) -> void:
	if not anfitrion():
		return
	for k in c.keys():
		config[k] = c[k]
	_sala.rpc(jugadores, config)


## "" si se puede empezar; si no, por qué
func motivo_no_empezar() -> String:
	if not anfitrion():
		return "Solo el anfitrión puede empezar."
	if jugadores.size() < 2:
		return "Hace falta al menos otro jugador."
	var vistos := {}
	for id in jugadores.keys():
		var p := String(jugadores[id]["pais"])
		if vistos.has(p):
			return "Dos jugadores han elegido %s." % PD.PAISES[p]["name"]
		vistos[p] = true
	return ""


func empezar() -> void:
	if motivo_no_empezar() != "":
		return
	if not reanudando.is_empty():
		_reanudar.rpc(String(reanudando["id"]), int(reanudando.get("dia", 0)), config)
		return
	_empezar.rpc(randi(), config)


# ------------------------------------------------------------------ guardar, reanudar y volver a entrar

## Un archivo por partida y por país: dos copias del juego en el mismo ordenador no se pisan
func _ruta(id: String, pais := "") -> String:
	return "user://enlinea_%s_%s.json" % [id, pais if pais != "" else GS.pais]


func _ruta_sala(id: String, pais := "") -> String:
	return "user://enlinea_%s_%s_sala.json" % [id, pais if pais != "" else GS.pais]


## Las partidas en línea guardadas en este ordenador (las que tienen su partida y su sala)
func partidas_guardadas() -> Array:
	var out := []
	var dir := DirAccess.open("user://")
	if dir == null:
		return out
	for f in dir.get_files():
		if f.begins_with("enlinea_") and f.ends_with("_sala.json"):
			var d = JSON.parse_string(FileAccess.get_file_as_string("user://" + f))
			if d is Dictionary and FileAccess.file_exists(_ruta(String(d.get("id", "")), String(d.get("mi_pais", "")))):
				out.append(d)
	out.sort_custom(func(a, b): return String(a.get("fecha", "")) > String(b.get("fecha", "")))
	return out


func borrar_guardada(id: String, pais := "") -> void:
	for p in [_ruta(id, pais), _ruta_sala(id, pais)]:
		if FileAccess.file_exists(p):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(p))


## Cada mes, junto a la partida de este ordenador, se guarda la sala (quién llevaba cada país, opciones, día)
func _guardar_sala() -> void:
	if partida_id == "" or GS.no_save:
		return
	var js := {}
	for id in jugadores.keys():
		js[String(jugadores[id]["pais"])] = {"name": jugadores[id]["name"], "party": jugadores[id]["party"], "look": jugadores[id].get("look", {})}
	for c in ausentes.keys():
		js[c] = ausentes[c]
	var d := {"id": partida_id, "jugadores": js, "config": config, "mi_pais": GS.pais, "dia": dia_mundo, "anfitrion": anfitrion(),
		"direccion": direccion, "fecha": Time.get_datetime_string_from_system(false, true)}
	var tmp := _ruta_sala(partida_id) + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(d))
		f.close()
		DirAccess.rename_absolute(ProjectSettings.globalize_path(tmp), ProjectSettings.globalize_path(_ruta_sala(partida_id)))


## El anfitrión prepara la sala para reanudar una partida guardada (cada jugador vuelve con su país)
func reanudar(meta: Dictionary, puerto := PUERTO, con_upnp := true, con_codigo := true) -> void:
	await crear(puerto, con_upnp, con_codigo)
	reanudando = meta
	config = meta.get("config", config)
	yo["pais"] = String(meta["mi_pais"])
	var mio: Dictionary = meta.get("jugadores", {}).get(yo["pais"], {})
	yo["party"] = String(mio.get("party", yo["party"]))
	jugadores = {1: yo.duplicate(true)}
	_sala.rpc(jugadores, config)
	estado.emit("Reanudando la partida del %s. Cuando estén todos (o los que vayan a jugar), pulse Reanudar." % String(meta.get("fecha", "")))


## Lo que falta para reanudar: los países guardados que aún no tienen jugador
func faltan() -> Array:
	var out := []
	if reanudando.is_empty():
		return out
	for c in reanudando.get("jugadores", {}).keys():
		var esta := false
		for id in jugadores.keys():
			if String(jugadores[id]["pais"]) == c:
				esta = true
		if not esta:
			out.append(c)
	return out


@rpc("authority", "call_local", "reliable")
func _reanudar(id: String, dia: int, cfg: Dictionary) -> void:
	config = cfg
	partida_id = id
	en_juego = true
	resultados = {}
	velocidad = 0
	_acc = 0.0
	# los que no han vuelto: su país, a la IA (pueden entrar más tarde)
	if anfitrion():
		ausentes = {}
		for c in faltan():
			ausentes[c] = reanudando["jugadores"][c]
	reanudando = {}
	_cargar_y_seguir(id, dia)


@rpc("authority", "call_remote", "reliable")
func _reincorporar(id: String, dia: int, j: Dictionary, cfg: Dictionary, vel: int, res: Dictionary) -> void:
	jugadores = j
	config = cfg
	partida_id = id
	resultados = res
	en_juego = true
	velocidad = vel
	_cargar_y_seguir(id, dia)


func _cargar_y_seguir(id: String, dia: int) -> void:
	GS.save_path = _ruta(id, String(jugadores.get(mi_id(), yo)["pais"]))
	GS.no_save = false
	if not GS.load_game():
		estado.emit("No se ha encontrado la partida guardada en este ordenador.")
		GS.save_path = GS.SAVE_PATH
		salir()
		return
	preparar_mundo(false)
	dia_mundo = maxi(dia, GS.day)
	reanudar_partida.emit()
	_seguir()


@rpc("authority", "call_local", "reliable")
func _vuelve(c: String, j: Dictionary) -> void:
	jugadores = j
	preparar_mundo(false)
	if GS.active and c != GS.pais:
		GS.toast.emit("Vuelve el jugador de %s." % W.COUNTRIES.get(c, {}).get("name", c), "info", "bandera")
	sala_cambiada.emit()


@rpc("any_peer", "call_remote", "reliable")
func _hola(datos: Dictionary) -> void:
	if not anfitrion():
		return
	var id := multiplayer.get_remote_sender_id()
	var guardadas: Dictionary = datos.get("guardadas", {})
	if en_juego:
		# vuelve alguien que se había desconectado: retoma su país desde su última partida guardada
		var su_pais := ""
		for gp in guardadas.get(partida_id, []):
			if ausentes.has(String(gp)):
				su_pais = String(gp)
		if su_pais != "":
			jugadores[id] = ausentes[su_pais]
			ausentes.erase(su_pais)
			_reincorporar.rpc_id(id, partida_id, dia_mundo, jugadores, config, velocidad, resultados)
			_vuelve.rpc(su_pais, jugadores)
			return
		_aviso.rpc_id(id, "La partida ya ha empezado.")
		return
	var d := datos.duplicate(true)
	d.erase("guardadas")
	# reanudando una partida guardada: solo entran quienes la jugaban, cada uno con su país
	if not reanudando.is_empty():
		# de los países que tiene guardados de esta partida, el que aún no tiene jugador
		var su := ""
		for gp in guardadas.get(String(reanudando["id"]), []):
			if String(gp) in faltan():
				su = String(gp)
		if su == "":
			_aviso.rpc_id(id, "Esta es una partida guardada: solo pueden entrar quienes la jugaban.")
			return
		d["pais"] = su
		var gj: Dictionary = reanudando.get("jugadores", {}).get(su, {})
		d["party"] = String(gj.get("party", d.get("party", "MP")))
		jugadores[id] = {"name": String(d.get("name", gj.get("name", "Jugador"))), "pais": su, "party": d["party"], "look": d.get("look", {})}
		_sala.rpc(jugadores, config)
		estado.emit("%s vuelve a la partida guardada (%s)." % [jugadores[id]["name"], PD.PAISES[su]["name"]])
		return
	if d.get("name", "") == "":
		d["name"] = "Jugador %d" % (jugadores.size() + 1)
	# si su país está cogido, se le da uno libre
	for otro in jugadores.keys():
		if String(jugadores[otro]["pais"]) == String(d.get("pais", "")):
			d["pais"] = _pais_libre(id)
			_aviso.rpc_id(id, "Su país ya estaba elegido: le toca %s (puede cambiarlo)." % PD.PAISES[d["pais"]]["name"])
			break
	_aplicar_cambio(id, d)
	estado.emit("%s se ha unido a la partida." % d["name"])


@rpc("any_peer", "call_remote", "reliable")
func _cambio(datos: Dictionary) -> void:
	if anfitrion() and not en_juego:
		_aplicar_cambio(multiplayer.get_remote_sender_id(), datos)


@rpc("authority", "call_local", "reliable")
func _sala(j: Dictionary, c: Dictionary) -> void:
	jugadores = j
	config = c
	if jugadores.has(mi_id()):
		yo["pais"] = String(jugadores[mi_id()]["pais"])
	sala_cambiada.emit()


@rpc("authority", "call_remote", "reliable")
func _aviso(texto: String) -> void:
	estado.emit(texto)
	if en_partida():
		GS.toast.emit(texto, "info", "info")


@rpc("authority", "call_local", "reliable")
func _empezar(semilla: int, cfg: Dictionary) -> void:
	config = cfg
	en_juego = true
	resultados = {}
	chat = []
	cortes_propios = {}
	velocidad = 0
	_acc = 0.0
	# cada ordenador guarda su partida (y la sala) cada mes en su archivo de esta partida en línea
	partida_id = "%08x" % (semilla & 0xffffffff)
	ausentes = {}
	var mio: Dictionary = jugadores.get(mi_id(), yo)
	GS.save_path = _ruta(partida_id, String(mio["pais"]))
	empezar_partida.emit({"name": mio["name"], "party": mio["party"], "difficulty": int(cfg["difficulty"]), "years": int(cfg["years"]),
		"mode": String(cfg["mode"]), "look": mio.get("look", {}), "pais": mio["pais"], "seed": semilla, "multi": true})


## Tras crear (o cargar) la partida en este ordenador: los otros jugadores ocupan el sitio de sus países en el mundo
func preparar_mundo(nueva := true) -> void:
	if not en_partida():
		return
	for id in jugadores.keys():
		if int(id) == mi_id():
			continue
		var c := String(jugadores[id]["pais"])
		if W.COUNTRIES.has(c):
			W.COUNTRIES[c]["leader"] = String(jugadores[id]["name"])
			W.COUNTRIES[c]["title"] = _titulo(c, String(jugadores[id].get("look", {}).get("g", "m")))
			if not (jugadores[id].get("look", {}) as Dictionary).is_empty():
				W.COUNTRIES[c]["look"] = jugadores[id]["look"]
		if nueva and GS.countries.has(c):
			GS.countries[c]["rel"] = 10.0
	if nueva:
		dia_mundo = GS.day
	if anfitrion():
		_precios.rpc(GS.mercado.get("precios", {}))
	_guardar_sala()


func _titulo(c: String, g := "m") -> String:
	var f := g == "f"
	match String(PD.PAISES.get(c, {}).get("regimen", "")):
		"monarquia":
			return "Emira" if f else "Emir"
		"junta":
			return "General-Presidenta" if f else "General-Presidente"
	return "Presidenta" if f else "Presidente"


# ------------------------------------------------------------------ reloj del mundo

func _process(delta: float) -> void:
	if not en_partida():
		return
	var ocupado := GS.holds > 0 and GS.active
	if anfitrion():
		ocupados[1] = ocupado
		var f := _factor()
		if velocidad > 0 and f > 0.0:
			_acc += delta * GS.SPEED_MULT[velocidad] * f
			var n := 0
			while _acc >= GS.DAY_SEC and n < 8:
				_acc -= GS.DAY_SEC
				n += 1
				dia_mundo += 1
				_dia.rpc(dia_mundo)
	elif ocupado != _ocupado_enviado:
		_ocupado_enviado = ocupado
		_ocupado.rpc_id(1, ocupado)


## Con alguien ocupado, el mundo va al 25 %; con todos ocupados, se para
func _factor() -> float:
	var n := 0
	var ocu := 0
	for id in jugadores.keys():
		if resultados.has(String(jugadores[id]["pais"])):
			continue
		n += 1
		if ocupados.get(id, false):
			ocu += 1
	if n == 0 or ocu == 0:
		return 1.0
	return 0.0 if ocu >= n else 0.25


## Avanza la partida de este ordenador hasta el día del mundo
func _seguir() -> void:
	var guard := 0
	while GS.active and not GS.game_ended and GS.day < dia_mundo and guard < 40:
		GS.advance_day()
		guard += 1


@rpc("authority", "call_local", "reliable")
func _dia(d: int) -> void:
	dia_mundo = d
	_seguir()


@rpc("any_peer", "call_remote", "reliable")
func _ocupado(o: bool) -> void:
	if anfitrion():
		ocupados[multiplayer.get_remote_sender_id()] = o


## Cualquiera cambia la velocidad (la pausa también): la decide el anfitrión para todos
func pedir_velocidad(s: int) -> void:
	if anfitrion():
		_vel.rpc(s)
	elif activo():
		_pedir_vel.rpc_id(1, s)


@rpc("any_peer", "call_remote", "reliable")
func _pedir_vel(s: int) -> void:
	if anfitrion():
		_vel.rpc(s)


@rpc("authority", "call_local", "reliable")
func _vel(s: int) -> void:
	velocidad = s
	_desde_red = true
	GS.set_speed(s)
	_desde_red = false


func desde_red() -> bool:
	return _desde_red


## Cada mes, el anfitrión manda los precios del mercado mundial (los mismos para todos)
func mes() -> void:
	if en_partida() and anfitrion():
		_precios.rpc(GS.mercado.get("precios", {}))
	if en_partida():
		_guardar_sala()


@rpc("authority", "call_remote", "reliable")
func _precios(p: Dictionary) -> void:
	if not GS.mercado.is_empty() and not p.is_empty():
		GS.mercado["precios"] = p.duplicate()
		# la gráfica de precios, con los del anfitrión
		for r in p.keys():
			var h: Array = GS.mercado.get("hist", {}).get(r, [])
			if not h.is_empty():
				h[h.size() - 1] = float(p[r])


## Lo que se aleja nuestra producción de lo normal: el anfitrión lo necesita para el precio mundial
func enviar_produccion(d: Dictionary) -> void:
	if en_partida() and not anfitrion() and multiplayer.has_multiplayer_peer():
		_produccion.rpc_id(1, GS.pais, d)


@rpc("any_peer", "call_remote", "reliable")
func _produccion(de: String, d: Dictionary) -> void:
	if anfitrion() and not GS.mercado.is_empty():
		if not GS.mercado.has("jug"):
			GS.mercado["jug"] = {}
		GS.mercado["jug"][de] = d.duplicate()


## Un país de la IA se compromete a cambiar su producción: cuenta en el precio mundial, que lleva el anfitrión
func ia_compromiso(c: String, r: String, d: float, hasta: int) -> void:
	if en_partida() and not anfitrion() and multiplayer.has_multiplayer_peer():
		_ia_compromiso.rpc_id(1, c, r, d, hasta)
	GS.Mercado.ia_compromiso(c, r, d, hasta)


@rpc("any_peer", "call_remote", "reliable")
func _ia_compromiso(c: String, r: String, d: float, hasta: int) -> void:
	if anfitrion():
		GS.Mercado.ia_compromiso(c, r, d, hasta)


# ------------------------------------------------------------------ entre jugadores

## Una acción de este jugador sobre el país de otro jugador
func accion(c: String, tipo: String, extra := {}) -> void:
	var id := peer_de(c)
	if id == 0 or not es_humano(c):
		return
	if tipo == "mensaje":
		chat.append({"pais": c, "texto": String(extra.get("texto", "")), "dia": GS.day, "mio": true})
	elif tipo == "corte":
		cortes_propios[c] = String(extra.get("recurso", ""))
	elif tipo == "reabrir":
		cortes_propios.erase(c)
	_accion.rpc_id(id, GS.pais, tipo, extra)


@rpc("any_peer", "call_remote", "reliable")
func _accion(de: String, tipo: String, extra: Dictionary) -> void:
	if not GS.active or GS.game_ended:
		return
	var nm := String(W.COUNTRIES.get(de, {}).get("name", de))
	var quien := "%s (%s)" % [nombre_de(de), nm]
	match tipo:
		"mensaje":
			var t := String(extra.get("texto", "")).substr(0, 240)
			chat.append({"pais": de, "texto": t, "dia": GS.day, "mio": false})
			GS.Negociacion.texto_recibido(de, t)
			GS.toast.emit("%s: «%s»" % [quien, t], "info", "telefono")
			mensaje.emit(de, t)
		"nego":
			# mesa de negociación: propuestas, contraofertas, aceptar, rechazar, retirar, romper contratos
			GS.Negociacion.recibir(de, extra)
			nego.emit(de, String(extra.get("tipo", "")))
		"aranceles":
			GS.apply_fx({"rel": {de: -12}, "economia": -1.5, "empresarios": -1}, "Aranceles de " + nm)
			GS.push_news("%s sube los aranceles a los productos de %s" % [nm, W.COUNTRY_NAME], 2)
		"tropas":
			GS.apply_fx({"rel": {de: -20}, "estabilidad": -2, "seguridad": -2, "militares": 1}, "Tropas de " + nm)
			GS.push_news("%s moviliza tropas en la frontera con %s" % [nm, W.COUNTRY_NAME], 3)
		"visita":
			GS.apply_fx({"rel": {de: 8}, "prestigio": 1}, "Visita de " + nm)
			GS.push_news("%s, de visita oficial en %s" % [quien, W.COUNTRY_NAME], 2)
		"ayuda":
			GS.apply_fx({"money": float(extra.get("dinero", 600)), "rel": {de: 11}}, "Ayuda de " + nm)
			GS.push_news("%s nos envía un paquete de ayuda" % nm, 2)
		"sanciones":
			GS.apply_fx({"rel": {de: -25}, "economia": -2.0, "empresarios": -2}, "Sanciones de " + nm)
			GS.push_news("%s impone sanciones económicas a %s" % [nm, W.COUNTRY_NAME], 3)
		"embajador":
			GS.apply_fx({"rel": {de: -15}}, "Diplomacia")
			GS.push_news("%s expulsa a nuestro embajador" % nm, 2)
		"embargo":
			var fx: Dictionary = GS.Mercado.embargo_recibido(de)
			GS.apply_fx(fx, "Embargo de " + nm)
			GS.push_news("%s decreta un embargo comercial contra %s" % [nm, W.COUNTRY_NAME], 3)
		"corte":
			GS.Mercado.cortar(de, String(extra.get("recurso", "gas")))
		"reabrir":
			GS.Mercado.fx({"fin_corte": String(extra.get("recurso", ""))})
			GS.apply_fx({"rel": {de: 6}}, nm, false)
		"pide_reabrir":
			var r := String(extra.get("recurso", ""))
			chat.append({"pais": de, "texto": "Le pide que reabra el suministro de %s." % _nombre_recurso(r), "dia": GS.day, "mio": false})
			GS.toast.emit("%s le pide que reabra el suministro de %s (globo terráqueo)" % [quien, _nombre_recurso(r)], "info", "telefono")
		"propuesta":
			_propuesta_recibida(de, String(extra.get("tratado", "comercio")))
		"respuesta":
			var tr := String(extra.get("tratado", "comercio"))
			if bool(extra.get("si", false)):
				GS.add_treaty(de, tr)
				GS.apply_fx({"rel": {de: 10}, "prestigio": 2}, "Tratado con " + nm)
				GS.push_news("%s y %s firman un %s" % [W.COUNTRY_NAME, nm, TRATADOS[tr]["name"].to_lower()], 3)
				GS.toast.emit("%s acepta el %s" % [quien, TRATADOS[tr]["name"].to_lower()], "good", "acuerdo")
			else:
				GS.apply_fx({"rel": {de: -4}}, nm, false)
				GS.toast.emit("%s rechaza el %s" % [quien, TRATADOS[tr]["name"].to_lower()], "warn", "acuerdo")


func _nombre_recurso(r: String) -> String:
	if r == "agua":
		return "agua del río Seco"
	return String(R.RECURSOS.get(r, {"name": r})["name"]).to_lower()


## Tratados que se pueden proponer a otro jugador
const TRATADOS := {
	"comercio": {"name": "Tratado comercial", "desc": "Menos aranceles entre los dos: más comercio y economía.", "fx": {"economia": 2, "empresarios": 2}},
	"defensa": {"name": "Acuerdo de defensa", "desc": "Ayuda mutua si uno es atacado: seguridad y prestigio.", "fx": {"seguridad": 2, "prestigio": 2, "militares": 2}},
	"energia": {"name": "Contrato energético", "desc": "Suministro de energía a precio fijo durante años.", "fx": {"economia": 1, "estabilidad": 1}},
}


func proponer(c: String, tratado: String) -> void:
	accion(c, "propuesta", {"tratado": tratado})
	GS.toast.emit("Propuesta enviada a %s" % nombre_de(c), "info", "acuerdo")


func _propuesta_recibida(de: String, tratado: String) -> void:
	var nm := String(W.COUNTRIES.get(de, {}).get("name", de))
	var t: Dictionary = TRATADOS.get(tratado, TRATADOS["comercio"])
	var si_fx: Dictionary = t["fx"].duplicate()
	si_fx["rel"] = {de: 10}
	si_fx["red"] = {"responder": de, "tratado": tratado, "si": true}
	GS.spawn({"id": "red_propuesta_%s_%d" % [de, GS.day], "type": "advisor", "who": "exteriores", "gen": true,
		"title": "%s propone un %s" % [nm, String(t["name"]).to_lower()],
		"text": "Presidente, %s, que gobierna %s, nos propone un %s. %s ¿Firmamos?" % [nombre_de(de), nm, String(t["name"]).to_lower(), t["desc"]],
		"choices": [
			{"t": "Firmar el %s." % String(t["name"]).to_lower(), "fx": si_fx, "rec": "exteriores"},
			{"t": "Rechazarlo con cortesía.", "fx": {"rel": {de: -4}, "red": {"responder": de, "tratado": tratado, "si": false}}}],
		"default": 1})


## Efecto «red» de una decisión: contestar a la propuesta de otro jugador
func fx(v: Dictionary) -> void:
	if not v.has("responder"):
		return
	var de := String(v["responder"])
	var tr := String(v.get("tratado", "comercio"))
	if bool(v.get("si", false)):
		GS.add_treaty(de, tr)
		GS.push_news("%s y %s firman un %s" % [W.COUNTRY_NAME, W.COUNTRIES.get(de, {}).get("name", de), TRATADOS[tr]["name"].to_lower()], 3)
	accion(de, "respuesta", {"tratado": tr, "si": bool(v.get("si", false))})


## Los titulares importantes de un país llegan a los demás (como noticia internacional)
func compartir_noticia(texto: String) -> void:
	if en_partida() and not _desde_red:
		_noticia.rpc(GS.pais, texto)


@rpc("any_peer", "call_remote", "reliable")
func _noticia(de: String, texto: String) -> void:
	if not GS.active:
		return
	_desde_red = true
	GS.push_news("%s · %s" % [W.COUNTRIES.get(de, {}).get("name", de), texto], 1)
	_desde_red = false


## Cuando la partida de este jugador termina (reelegido, golpe, derrota...), los demás se enteran
func fin_propio(reason: String) -> void:
	if en_partida():
		_fin.rpc(GS.pais, reason)
		# la partida de este jugador ha terminado: su archivo en línea ya no sirve
		borrar_guardada(partida_id)


@rpc("any_peer", "call_local", "reliable")
func _fin(de: String, reason: String) -> void:
	resultados[de] = reason
	if de != GS.pais and GS.active:
		var nm := String(W.COUNTRIES.get(de, {}).get("name", de))
		GS.toast.emit("%s (%s) deja el poder: %s" % [nombre_de(de), nm, FINALES.get(reason, reason)], "info", "bandera")
		GS.push_news("Cambio de gobierno en %s: %s" % [nm, FINALES.get(reason, reason)], 2)


const FINALES := {"reelegido": "reelegido", "derrota": "pierde las elecciones", "revolucion": "revuelta popular", "censura": "moción de censura",
	"confianza": "pierde la confianza", "golpe": "golpe de Estado", "bancarrota": "bancarrota", "casino": "escándalo del casino",
	"purgado": "purgado por el Partido", "golpe_palacio": "golpe de palacio", "contragolpe": "contragolpe", "consolidado": "consolida su poder",
	"transicion": "transición democrática", "limite": "límite de mandatos"}


@rpc("authority", "call_local", "reliable")
func _se_fue(c: String) -> void:
	for id in jugadores.keys():
		if String(jugadores[id]["pais"]) == c:
			jugadores.erase(id)
			break
	# su producción ya no cuenta para el precio mundial (la lleva la IA)
	if not GS.mercado.is_empty():
		GS.mercado.get("jug", {}).erase(c)
	if GS.active:
		GS.toast.emit("El jugador de %s se ha desconectado: su país pasa a la IA." % W.COUNTRIES.get(c, {}).get("name", c), "warn", "alerta")
	sala_cambiada.emit()


func _exit_tree() -> void:
	salir()
