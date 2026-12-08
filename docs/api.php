<?php
// Login og "Vælg"-stemmer til brrrrbow.dk. Kræver PHP (one.com webhotel).
// Data gemmes i _users.php og _votes.php ved siden af denne fil. De starter med en exit-linje,
// så de ikke kan læses direkte i browseren.
declare(strict_types=1);

session_set_cookie_params(['lifetime' => 60 * 60 * 24 * 60, 'path' => '/', 'secure' => true, 'httponly' => true, 'samesite' => 'Lax']);
ini_set('session.gc_maxlifetime', (string)(60 * 60 * 24 * 60));
session_start();
header('Content-Type: application/json; charset=utf-8');
header('Cache-Control: no-store');

const GUARD = "<?php exit; ?>\n";
$USERS = __DIR__ . '/_users.php';
$VOTES = __DIR__ . '/_votes.php';

function load(string $file): array {
    if (!is_file($file)) return [];
    $raw = (string)file_get_contents($file);
    if (str_starts_with($raw, GUARD)) $raw = substr($raw, strlen(GUARD));
    $d = json_decode($raw, true);
    return is_array($d) ? $d : [];
}
function save(string $file, array $d): void {
    file_put_contents($file, GUARD . json_encode($d, JSON_UNESCAPED_UNICODE | JSON_PRETTY_PRINT), LOCK_EX);
}
function out(array $d, int $code = 200): never { http_response_code($code); echo json_encode($d, JSON_UNESCAPED_UNICODE); exit; }
function fail(string $msg, int $code = 400): never { out(['error' => $msg], $code); }
function me(): ?string { return $_SESSION['user'] ?? null; }
function state(): never {
    global $VOTES;
    $votes = load($VOTES);
    $mine = [];
    if (me() !== null) foreach ($votes as $k => $names) if (in_array(me(), $names, true)) $mine[] = $k;
    out(['user' => me(), 'votes' => (object)$votes, 'mine' => $mine]);
}

// ---------- chat ----------
$CHAT = __DIR__ . '/_chat.php';
$IMG_DIR = __DIR__ . '/chat-img';
const CHAT_KEEP = 300;   // newest messages kept; older ones (and their pictures) are deleted
const ADMIN = 'Robin';   // may delete any message
function chat_out(int $since = 0): never {
    global $CHAT;
    $msgs = array_values(array_filter(load($CHAT), fn($m) => $m['id'] > $since));
    out(['user' => me(), 'admin' => me() === ADMIN, 'messages' => $msgs]);
}

// ---------- kuponer (screenshots of people's own bet slips) ----------
$SLIPS = __DIR__ . '/_slips.php';
$SLIP_DIR = __DIR__ . '/slip-img';
const SLIPS_KEEP = 500;   // newest slips kept; older ones (and their pictures) are deleted
function slips_out(): never {
    global $SLIPS;
    out(['user' => me(), 'admin' => me() === ADMIN, 'slips' => array_reverse(load($SLIPS))]);
}
// the betting day, as the bot counts it: Danish time, a day runs 06:00-06:00
function bet_day(): string {
    $d = new DateTime('now', new DateTimeZone('Europe/Copenhagen'));
    return $d->modify('-6 hours')->format('Y-m-d');
}

// ---------- push notifications ----------
// Phones subscribe here. A push carries no text: the phone then asks ?a=pushnews what to show.
// That way nothing has to be encrypted, and PHP only needs openssl to sign the request (VAPID).
// The signing key lives in _push_keys.php, which you upload yourself (it is not on GitHub).
$PUSH = __DIR__ . '/_push.php';
$PUSH_KEYS = __DIR__ . '/_push_keys.php';
$PUSH_LAST = __DIR__ . '/_push_last.php';
const PUSH_TOKEN_SHA256 = '0c4c42c08f93b31c6797f893b4af2f743087c42732b18068fc8ae8f171bee0e3';   // GitHub's PUSH_TOKEN; only its hash is here
const CHAT_PUSH_GAP = 180;   // seconds: at most one chat notification this often
function push_token_ok(): bool {
    $t = (string)($_SERVER['HTTP_X_PUSH_TOKEN'] ?? '');
    return $t !== '' && hash_equals(PUSH_TOKEN_SHA256, hash('sha256', $t));
}
function b64u(string $s): string { return rtrim(strtr(base64_encode($s), '+/', '-_'), '='); }
// openssl signs ECDSA as DER; web push wants the two 32-byte numbers r and s side by side
function der_to_raw(string $der): string {
    $rl = ord($der[3]); $r = substr($der, 4, $rl);
    $sl = ord($der[5 + $rl]); $s = substr($der, 6 + $rl, $sl);
    $fix = fn(string $x) => str_pad(ltrim($x, "\0"), 32, "\0", STR_PAD_LEFT);
    return $fix($r) . $fix($s);
}
function vapid_header(string $endpoint, array $keys): ?string {
    $u = parse_url($endpoint);
    $head = b64u(json_encode(['typ' => 'JWT', 'alg' => 'ES256']));
    $claims = b64u(json_encode(['aud' => $u['scheme'] . '://' . $u['host'] . (isset($u['port']) ? ':' . $u['port'] : ''), 'exp' => time() + 12 * 3600,
        'sub' => 'https://' . ($_SERVER['HTTP_HOST'] ?? 'localhost')]));
    if (!openssl_sign("$head.$claims", $der, $keys['pem'], OPENSSL_ALGO_SHA256)) return null;
    return 'vapid t=' . "$head.$claims." . b64u(der_to_raw($der)) . ', k=' . $keys['pub'];
}
// sends one notification to every subscribed phone (except the person who caused it)
function push_send(string $title, string $body, string $url, string $tag, ?string $skipUser = null): int {
    global $PUSH, $PUSH_KEYS, $PUSH_LAST;
    $keys = load($PUSH_KEYS);
    if (empty($keys['pem']) || empty($keys['pub']) || !function_exists('curl_multi_init')) return 0;
    save($PUSH_LAST, ['title' => $title, 'body' => $body, 'url' => $url, 'tag' => $tag, 'ts' => time()]);
    $subs = load($PUSH);
    $mh = curl_multi_init(); $handles = [];
    foreach ($subs as $k => $sub) {
        if ($skipUser !== null && ($sub['user'] ?? null) === $skipUser) continue;
        $auth = vapid_header($sub['endpoint'], $keys);
        if ($auth === null) continue;
        $ch = curl_init($sub['endpoint']);
        curl_setopt_array($ch, [CURLOPT_POST => true, CURLOPT_POSTFIELDS => '', CURLOPT_RETURNTRANSFER => true, CURLOPT_TIMEOUT => 8,
            CURLOPT_HTTPHEADER => ['TTL: 43200', 'Urgency: normal', 'Content-Length: 0', 'Authorization: ' . $auth]]);
        curl_multi_add_handle($mh, $ch); $handles[$k] = $ch;
    }
    do { $st = curl_multi_exec($mh, $running); if ($running) curl_multi_select($mh, 1); } while ($running && $st === CURLM_OK);
    $gone = []; $sent = 0;
    foreach ($handles as $k => $ch) {
        $code = curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
        if ($code === 404 || $code === 410) $gone[] = $k; elseif ($code >= 200 && $code < 300) $sent++;
        curl_multi_remove_handle($mh, $ch); curl_close($ch);
    }
    curl_multi_close($mh);
    if ($gone) { $subs = load($PUSH); foreach ($gone as $k) unset($subs[$k]); save($PUSH, $subs); }   // phone uninstalled or said no
    return $sent;
}

$a = $_GET['a'] ?? '';
if ($_SERVER['REQUEST_METHOD'] === 'GET') {
    if ($a === 'state') state();
    if ($a === 'chat') chat_out((int)($_GET['since'] ?? 0));
    if ($a === 'slips') slips_out();
    if ($a === 'pushnews') { $m = load($PUSH_LAST); out(['title' => $m['title'] ?? 'Dagens Picks', 'body' => $m['body'] ?? 'Der er nyt på siden', 'url' => $m['url'] ?? './', 'tag' => $m['tag'] ?? 'picks']); }
    fail('Ukendt handling');
}
if ($_SERVER['REQUEST_METHOD'] !== 'POST') fail('Kun GET/POST', 405);

// Only accept JSON POSTs from this site (blocks simple cross-site form posts).
if (!str_contains($_SERVER['CONTENT_TYPE'] ?? '', 'application/json')) fail('Forkert format', 415);
$origin = $_SERVER['HTTP_ORIGIN'] ?? '';
if ($origin !== '' && parse_url($origin, PHP_URL_HOST) !== ($_SERVER['HTTP_HOST'] ?? '')) fail('Forkert afsender', 403);
$in = json_decode((string)file_get_contents('php://input'), true) ?: [];

if ($a === 'signup' || $a === 'login') {
    $u = trim((string)($in['user'] ?? ''));
    $p = (string)($in['pass'] ?? '');
    if (!preg_match('/^[\p{L}0-9_.-]{2,20}$/u', $u)) fail('Brugernavn: 2-20 tegn, bogstaver, tal, _ . -');
    if (strlen($p) < 4 || strlen($p) > 100) fail('Koden skal være mindst 4 tegn');
    $users = load($USERS);
    $key = mb_strtolower($u);
    if ($a === 'signup') {
        if (isset($users[$key])) fail('Brugernavnet er taget');
        if (count($users) >= 500) fail('Der kan ikke oprettes flere brugere lige nu');
        $users[$key] = ['name' => $u, 'hash' => password_hash($p, PASSWORD_DEFAULT), 'created' => date('c')];
        save($USERS, $users);
    } else {
        usleep(300000);   // slows down password guessing
        if (!isset($users[$key]) || !password_verify($p, $users[$key]['hash'])) fail('Forkert brugernavn eller kode', 401);
    }
    session_regenerate_id(true);
    $_SESSION['user'] = $users[$key]['name'];
    state();
}

if ($a === 'logout') { $_SESSION = []; session_destroy(); out(['user' => null]); }

if ($a === 'vote') {
    if (me() === null) fail('Log ind først', 401);
    $k = (string)($in['key'] ?? '');
    if (!preg_match('/^\d{4}-\d{2}-\d{2}\|.{1,120}$/u', $k)) fail('Ukendt bet');
    $fh = fopen(__FILE__, 'r');   // lock on this script, so two votes at once don't overwrite each other
    flock($fh, LOCK_EX);
    $votes = load($VOTES);
    $names = $votes[$k] ?? [];
    $names = array_values(array_filter($names, fn($n) => $n !== me()));
    if (!empty($in['on'])) $names[] = me();
    if ($names) $votes[$k] = $names; else unset($votes[$k]);
    save($VOTES, $votes);
    flock($fh, LOCK_UN);
    fclose($fh);
    state();
}

if ($a === 'say') {
    if (me() === null) fail('Log ind for at skrive', 401);
    if (time() - ($_SESSION['last_say'] ?? 0) < 2) fail('Vent lige et øjeblik', 429);
    $text = trim((string)($in['text'] ?? ''));
    if (mb_strlen($text) > 1000) fail('Beskeden er for lang (max 1000 tegn)');
    $img = null;
    if (!empty($in['img'])) {
        // the page sends a downscaled picture as a data URL; check it really is a picture before saving it
        if (!preg_match('#^data:image/(jpeg|png|webp);base64,([A-Za-z0-9+/=]+)$#', (string)$in['img'], $m)) fail('Ukendt billedformat');
        $bin = base64_decode($m[2], true);
        if ($bin === false || strlen($bin) > 2_500_000) fail('Billedet er for stort');
        $info = @getimagesizefromstring($bin);
        $ext = [IMAGETYPE_JPEG => 'jpg', IMAGETYPE_PNG => 'png', IMAGETYPE_WEBP => 'webp'][$info[2] ?? 0] ?? null;
        if ($ext === null) fail('Filen er ikke et billede');
        if (!is_dir($IMG_DIR)) mkdir($IMG_DIR, 0755);
        $img = 'chat-img/' . bin2hex(random_bytes(12)) . '.' . $ext;
        file_put_contents(__DIR__ . '/' . $img, $bin);
    }
    if ($text === '' && $img === null) fail('Skriv en besked eller indsæt et billede');
    $fh = fopen(__FILE__, 'r');
    flock($fh, LOCK_EX);
    $msgs = load($CHAT);
    $id = $msgs ? end($msgs)['id'] + 1 : 1;
    $msgs[] = ['id' => $id, 'user' => me(), 'text' => $text, 'img' => $img, 'ts' => date('c')];
    while (count($msgs) > CHAT_KEEP) { $old = array_shift($msgs); if (!empty($old['img'])) @unlink(__DIR__ . '/' . $old['img']); }
    save($CHAT, $msgs);
    flock($fh, LOCK_UN);
    fclose($fh);
    $_SESSION['last_say'] = time();
    $last = load($PUSH_LAST);
    if (($last['tag'] ?? '') !== 'chat' || time() - (int)($last['ts'] ?? 0) > CHAT_PUSH_GAP) {
        push_send('💬 ' . me() . ' i chatten', $text !== '' ? mb_substr($text, 0, 120) : '📷 Har sendt et billede', './#chat', 'chat', me());
    }
    chat_out();
}

if ($a === 'unsay') {
    if (me() === null) fail('Log ind først', 401);
    $id = (int)($in['id'] ?? 0);
    $fh = fopen(__FILE__, 'r');
    flock($fh, LOCK_EX);
    $msgs = load($CHAT);
    foreach ($msgs as $i => $m) {
        if ($m['id'] !== $id) continue;
        if ($m['user'] !== me() && me() !== ADMIN) fail('Du kan kun slette dine egne beskeder', 403);
        if (!empty($m['img'])) @unlink(__DIR__ . '/' . $m['img']);
        array_splice($msgs, $i, 1);
        save($CHAT, $msgs);
        break;
    }
    flock($fh, LOCK_UN);
    fclose($fh);
    chat_out();
}

if ($a === 'slip') {
    if (me() === null) fail('Log ind for at uploade en kupon', 401);
    if (time() - ($_SESSION['last_slip'] ?? 0) < 5) fail('Vent lige et øjeblik', 429);
    // the page sends a downscaled picture as a data URL; check it really is a picture before saving it
    if (!preg_match('#^data:image/(jpeg|png|webp);base64,([A-Za-z0-9+/=]+)$#', (string)($in['img'] ?? ''), $m)) fail('Vælg et skærmbillede af kuponen');
    $bin = base64_decode($m[2], true);
    if ($bin === false || strlen($bin) > 2_500_000) fail('Billedet er for stort');
    $info = @getimagesizefromstring($bin);
    $ext = [IMAGETYPE_JPEG => 'jpg', IMAGETYPE_PNG => 'png', IMAGETYPE_WEBP => 'webp'][$info[2] ?? 0] ?? null;
    if ($ext === null) fail('Filen er ikke et billede');
    if (!is_dir($SLIP_DIR)) mkdir($SLIP_DIR, 0755);
    $img = 'slip-img/' . bin2hex(random_bytes(12)) . '.' . $ext;
    file_put_contents(__DIR__ . '/' . $img, $bin);
    $fh = fopen(__FILE__, 'r');
    flock($fh, LOCK_EX);
    $slips = load($SLIPS);
    $id = $slips ? end($slips)['id'] + 1 : 1;
    $slips[] = ['id' => $id, 'user' => me(), 'date' => bet_day(), 'ts' => date('c'), 'img' => $img, 'result' => 'pending'];
    while (count($slips) > SLIPS_KEEP) { $old = array_shift($slips); @unlink(__DIR__ . '/' . $old['img']); }
    save($SLIPS, $slips);
    flock($fh, LOCK_UN);
    fclose($fh);
    $_SESSION['last_slip'] = time();
    push_send('🧾 ' . me() . ' har uploadet en kupon', 'Se den under Kuponer', './#slips', 'slip', me());
    slips_out();
}

// the player (or the admin) says whether the slip came in
if ($a === 'slipres') {
    if (me() === null) fail('Log ind først', 401);
    $id = (int)($in['id'] ?? 0);
    $res = (string)($in['result'] ?? '');
    if (!in_array($res, ['won', 'lost', 'pending'], true)) fail('Ukendt resultat');
    $fh = fopen(__FILE__, 'r');
    flock($fh, LOCK_EX);
    $slips = load($SLIPS);
    foreach ($slips as $i => $sl) {
        if ($sl['id'] !== $id) continue;
        if ($sl['user'] !== me() && me() !== ADMIN) { flock($fh, LOCK_UN); fail('Du kan kun markere dine egne kuponer', 403); }
        $slips[$i]['result'] = $res;
        save($SLIPS, $slips);
        break;
    }
    flock($fh, LOCK_UN);
    fclose($fh);
    slips_out();
}

if ($a === 'unslip') {
    if (me() === null) fail('Log ind først', 401);
    $id = (int)($in['id'] ?? 0);
    $fh = fopen(__FILE__, 'r');
    flock($fh, LOCK_EX);
    $slips = load($SLIPS);
    foreach ($slips as $i => $sl) {
        if ($sl['id'] !== $id) continue;
        if ($sl['user'] !== me() && me() !== ADMIN) { flock($fh, LOCK_UN); fail('Du kan kun slette dine egne kuponer', 403); }
        @unlink(__DIR__ . '/' . $sl['img']);
        array_splice($slips, $i, 1);
        save($SLIPS, $slips);
        break;
    }
    flock($fh, LOCK_UN);
    fclose($fh);
    slips_out();
}

if ($a === 'pushsub' || $a === 'pushunsub') {
    $sub = $in['sub'] ?? null;
    $ep = is_array($sub) ? (string)($sub['endpoint'] ?? '') : '';
    if (!preg_match('#^https://[^\s]{10,600}$#', $ep)) fail('Ukendt abonnement');
    $fh = fopen(__FILE__, 'r');
    flock($fh, LOCK_EX);
    $subs = load($PUSH);
    $key = hash('sha256', $ep);
    if ($a === 'pushsub') {
        $k = $sub['keys'] ?? [];
        $p256 = (string)($k['p256dh'] ?? ''); $auth = (string)($k['auth'] ?? '');
        if (!preg_match('/^[A-Za-z0-9_-]{40,200}$/', $p256) || !preg_match('/^[A-Za-z0-9_-]{10,60}$/', $auth)) { flock($fh, LOCK_UN); fail('Ukendt abonnement'); }
        if (!isset($subs[$key]) && count($subs) >= 1000) { flock($fh, LOCK_UN); fail('Der er for mange abonnenter lige nu'); }
        $subs[$key] = ['endpoint' => $ep, 'keys' => ['p256dh' => $p256, 'auth' => $auth], 'user' => me(), 'ts' => date('c')];
    } else {
        unset($subs[$key]);
    }
    save($PUSH, $subs);
    flock($fh, LOCK_UN);
    fclose($fh);
    out(['ok' => true]);
}

// GitHub calls this each morning after the bot has run
if ($a === 'pushpicks') {
    if (!push_token_ok()) fail('Ingen adgang', 403);
    $title = mb_substr(trim((string)($in['title'] ?? 'Dagens picks er klar')), 0, 80);
    $body = mb_substr(trim((string)($in['body'] ?? '')), 0, 200);
    out(['ok' => true, 'sent' => push_send($title, $body, './#picks', 'picks')]);
}

fail('Ukendt handling');
