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

$a = $_GET['a'] ?? '';
if ($_SERVER['REQUEST_METHOD'] === 'GET') { if ($a === 'state') state(); fail('Ukendt handling'); }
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

fail('Ukendt handling');
