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

$a = $_GET['a'] ?? '';
if ($_SERVER['REQUEST_METHOD'] === 'GET') {
    if ($a === 'state') state();
    if ($a === 'chat') chat_out((int)($_GET['since'] ?? 0));
    if ($a === 'slips') slips_out();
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
    $note = trim((string)($in['note'] ?? ''));
    if (mb_strlen($note) > 200) fail('Noten er for lang (max 200 tegn)');
    $odds = null;
    $rawOdds = trim(str_replace(',', '.', (string)($in['odds'] ?? '')));
    if ($rawOdds !== '') {
        if (!is_numeric($rawOdds) || (float)$rawOdds < 1.01 || (float)$rawOdds > 10000) fail('Odds skal være et tal, fx 1.35');
        $odds = round((float)$rawOdds, 2);
    }
    // the matches on the slip, read from the picture and checked by the player
    $legs = [];
    foreach (array_slice(is_array($in['legs'] ?? null) ? $in['legs'] : [], 0, 15) as $leg) {
        $pick = trim((string)($leg['pick'] ?? ''));
        $lo = trim(str_replace(',', '.', (string)($leg['odds'] ?? '')));
        if ($pick === '' && $lo === '') continue;
        if ($pick === '' || mb_strlen($pick) > 80) fail('Hver kamp skal have et navn (max 80 tegn)');
        if (!is_numeric($lo) || (float)$lo < 1.01 || (float)$lo > 1000) fail("Odds for \"$pick\" skal være et tal, fx 1.19");
        $legs[] = ['pick' => $pick, 'odds' => round((float)$lo, 2)];
    }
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
    $slips[] = ['id' => $id, 'user' => me(), 'date' => bet_day(), 'ts' => date('c'), 'img' => $img, 'note' => $note, 'odds' => $odds, 'legs' => $legs];
    while (count($slips) > SLIPS_KEEP) { $old = array_shift($slips); @unlink(__DIR__ . '/' . $old['img']); }
    save($SLIPS, $slips);
    flock($fh, LOCK_UN);
    fclose($fh);
    $_SESSION['last_slip'] = time();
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

fail('Ukendt handling');
