#!/usr/bin/env perl
# blackout-bandits.pl - find GB generators that withdraw capacity and then get
# paid high Balancing Mechanism prices to supply it. See POD at the end
# (perldoc blackout-bandits.pl) for method, options and output format.
use strict;
use warnings;

use Getopt::Long qw(GetOptions);
use Pod::Usage qw(pod2usage);
use HTTP::Tiny;
use POSIX qw(strftime mktime);
use Time::Local qw(timegm);
use Time::HiRes qw(sleep);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use Fcntl qw(:flock);
use IO::Compress::Gzip qw(gzip $GzipError);
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use Digest::MD5 qw(md5_hex);
use List::Util qw(max min sum0);
use Encode ();

our $VERSION        = '1.0.0';
my  $ANALYSIS_VERSION = 5;    # bump when detection logic changes; forces re-analysis
my  $ATTRIBUTION    = 'Contains BMRS data (c) Elexon Limited copyright and database right';

# ---------------------------------------------------------------- JSON backend
# Uses a fast XS module when installed (strongly recommended for the backfill),
# otherwise the core pure-Perl JSON::PP.
my ($JSON_C, $JSON_P);
for my $m (qw(Cpanel::JSON::XS JSON::XS JSON::PP)) {
    next unless eval "require $m; 1";
    $JSON_C = $m->new->utf8->canonical;
    $JSON_P = $m->new->utf8->canonical->pretty;
    last;
}

# ---------------------------------------------------------------- options
my %OPT = (
    data           => 'data',
    out            => 'out',
    api            => 'https://data.elexon.co.uk/bmrs/api/v1',
    years          => 7, # now hard coded as 2020
    refresh        => 2,
    delay          => 0.3,
    retries        => 6,
    timeout        => 180,
    batch          => 40,
    fuels          => 'CCGT,OCGT,COAL,OIL,BIOMASS,GAS',
    price_floor    => 250,
    price_multiple => 2.5,
    min_drop_mw    => 50,
    min_drop_frac  => 0.3,
    lookback_hours => 6,
    min_mwh        => 5,
    recent_days    => 90,
);
GetOptions(
    \%OPT,
    'data=s', 'out=s', 'api=s', 'years=f', 'refresh=i', 'from=s', 'to=s',
    'delay=f', 'retries=i', 'timeout=i', 'batch=i', 'curl!',
    'fuels=s', 'price-floor=f', 'price-multiple=f', 'min-drop-mw=f',
    'min-drop-frac=f', 'lookback-hours=f', 'min-mwh=f', 'recent-days=i', 'names=s',
    'fetch!', 'analyse!', 'reanalyse', 'quiet', 'verbose', 'help|h', 'man',
) or pod2usage(2);
pod2usage(1) if $OPT{help};
pod2usage(-verbose => 2) if $OPT{man};
# Getopt stores dashed names as given; normalise to underscores.
for my $k (keys %OPT) { (my $n = $k) =~ tr/-/_/; $OPT{$n} = delete $OPT{$k} if $n ne $k }
$OPT{fetch}   //= 1;
$OPT{analyse} //= 1;
$OPT{api} =~ s{/+$}{};

# Settlement days are UK local days.
$ENV{TZ} = 'Europe/London';
POSIX::tzset();

my %FUEL = map { uc($_) => 1 } grep { length } split /\s*,\s*/, $OPT{fuels};

# ---------------------------------------------------------------- logging
sub logmsg { return if $OPT{quiet}; print STDERR strftime('[%Y-%m-%d %H:%M:%S] ', localtime), @_, "\n" }
sub debug  { logmsg(@_) if $OPT{verbose} }

# ---------------------------------------------------------------- dates/times
sub date_add {
    my ($d, $n) = @_;
    my ($y, $m, $dd) = $d =~ /^(\d{4})-(\d\d)-(\d\d)$/ or die "bad date '$d'\n";
    return strftime('%Y-%m-%d', gmtime(timegm(0, 0, 12, $dd, $m - 1, $y) + 86400 * $n));
}

sub local_midnight {    # epoch of 00:00 Europe/London on date
    my ($y, $m, $d) = split /-/, shift;
    return mktime(0, 0, 0, $d, $m - 1, $y - 1900, 0, 0, -1);
}

sub day_slots {         # epochs of each settlement period start (46/48/50 per day)
    my $d  = shift;
    my $s  = local_midnight($d);
    my $e  = local_midnight(date_add($d, 1));
    my @sl;
    for (my $t = $s; $t < $e; $t += 1800) { push @sl, $t }
    return @sl;
}

sub iso2epoch {
    my $s = shift // return;
    my ($Y, $M, $D, $h, $mi, $se, $tz) =
      $s =~ /^(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d)(?::(\d\d)(?:\.\d+)?)?(Z|[+-]\d\d:?\d\d)?$/
      or return;
    my $t = timegm($se // 0, $mi, $h, $D, $M - 1, $Y);
    if ($tz && $tz ne 'Z') {
        my ($sign, $oh, $om) = $tz =~ /([+-])(\d\d):?(\d\d)/;
        $t -= ($sign eq '+' ? 1 : -1) * ($oh * 3600 + $om * 60);
    }
    return $t;
}

sub epoch2iso { strftime('%Y-%m-%dT%H:%M:%SZ', gmtime shift) }

sub date_range {
    my ($from, $to) = @_;
    my @d;
    for (my $d = $from; $d le $to; $d = date_add($d, 1)) { push @d, $d }
    return @d;
}

# ---------------------------------------------------------------- files
sub write_file_atomic {
    my ($path, $bytes) = @_;
    make_path(dirname($path));
    my $tmp = "$path.tmp$$";
    open my $fh, '>:raw', $tmp or die "write $tmp: $!\n";
    print {$fh} $bytes;
    close $fh or die "close $tmp: $!\n";
    rename $tmp, $path or die "rename $tmp: $!\n";
}

sub write_gz_json {
    my ($path, $data) = @_;
    my $json = $JSON_C->encode($data);
    my $gz;
    gzip(\$json => \$gz) or die "gzip failed: $GzipError\n";
    write_file_atomic($path, $gz);
}

sub read_gz_json {
    my $path = shift;
    return unless -e $path;
    my $buf;
    gunzip($path => \$buf) or die "gunzip $path: $GunzipError\n";
    return $JSON_C->decode($buf);
}

sub write_json { my ($path, $data) = @_; write_file_atomic($path, $JSON_P->encode($data)) }

sub read_json {
    my $path = shift;
    return unless -e $path;
    open my $fh, '<:raw', $path or die "read $path: $!\n";
    local $/;
    my $s = <$fh>;
    return $JSON_C->decode($s);
}

sub raw_dir { my $d = shift; return "$OPT{data}/raw/" . substr($d, 0, 4) . "/$d" }

# ---------------------------------------------------------------- HTTP
my $HTTP = HTTP::Tiny->new(
    agent      => "blackout-bandits/$VERSION ",
    timeout    => $OPT{timeout},
    verify_SSL => 1,
);
my $USE_CURL = $OPT{curl} // ($OPT{api} =~ /^https:/ && !HTTP::Tiny->can_ssl);

sub uri_escape { my $s = shift; $s =~ s/([^A-Za-z0-9\-._~])/sprintf('%%%02X', ord $1)/ge; $s }

sub http_get {
    my $url = shift;
    unless ($USE_CURL) {
        my $r = $HTTP->get($url);
        return ($r->{status}, $r->{content} // '');
    }
    open(my $fh, '-|', 'curl', '-sS', '--compressed', '-m', $OPT{timeout},
        '-A', "blackout-bandits/$VERSION", '-w', "\n%{http_code}", $url)
      or die "cannot run curl: $!\n";
    local $/;
    my $out = <$fh> // '';
    close $fh;
    my ($body, $code) = $out =~ /\A(.*)\n(\d{3})\z/s or return (599, $out);
    return ($code, $body);
}

my $LAST_REQUEST = 0;

sub api_get {
    my ($path, $params) = @_;
    my $url = $OPT{api} . $path;
    my $qs  = join '&', map { uri_escape($_->[0]) . '=' . uri_escape($_->[1]) } @{ $params || [] };
    $url .= "?$qs" if length $qs;
    for my $attempt (1 .. $OPT{retries}) {
        my $wait = $OPT{delay} - (Time::HiRes::time() - $LAST_REQUEST);
        sleep($wait) if $wait > 0;
        $LAST_REQUEST = Time::HiRes::time();
        debug("GET $url");
        my ($status, $body) = http_get($url);
        if ($status == 200) {
            my $data = eval { $JSON_C->decode($body) };
            die "bad JSON from $url: $@\n" if $@;
            return rows_of($data);
        }
        return [] if $status == 404;
        if ($status == 429 || $status >= 500) {
            my $back = min(300, 5 * 2**($attempt - 1));
            logmsg("HTTP $status from $path, retry $attempt/$OPT{retries} in ${back}s");
            sleep($back);
            next;
        }
        die "HTTP $status for $url: " . substr($body, 0, 300) . "\n";
    }
    die "giving up on $url after $OPT{retries} attempts\n";
}

# Stream endpoints return a bare array; others wrap rows in {data: [...]}.
sub rows_of {
    my $d = shift;
    return $d if ref $d eq 'ARRAY';
    return $d->{data} if ref $d eq 'HASH' && ref $d->{data} eq 'ARRAY';
    return [];
}

# ---------------------------------------------------------------- reference data
# Optional display names for units Elexon leaves unnamed (or names badly).
# CSV lines "unit,name"; unit is the Elexon ID (T_RYHPS-1) or NGC ID (RYHPS-1).
my $NAMES_DIGEST = '';

sub load_names {
    my $path = $OPT{names} // "$OPT{data}/unit-names.csv";
    return {} unless -e $path;
    open my $fh, '<:encoding(UTF-8)', $path or die "read $path: $!\n";
    my (%n, $raw);
    while (my $line = <$fh>) {
        $raw .= $line;
        $line =~ s/^\x{FEFF}//;
        next if $line =~ /^\s*(?:#|$)/;
        my ($id, $name) = $line =~ /^\s*"?([^",]+?)"?\s*,\s*"?(.*?)"?\s*$/ or next;
        next if lc $id eq 'bm_unit' || lc $id eq 'unit';    # header row
        $n{$id} = $name if length $name;
    }
    close $fh;
    $NAMES_DIGEST = md5_hex(Encode::encode('UTF-8', $raw // ''));
    logmsg(sprintf 'Loaded %d unit name(s) from %s', scalar keys %n, $path);
    return \%n;
}

sub load_units {
    my $path = "$OPT{data}/reference/bmunits.json.gz";
    if ($OPT{fetch}) {
        my $rows = eval { api_get('/reference/bmunits/all') };
        if ($rows && @$rows) { write_gz_json($path, $rows) }
        else { logmsg('WARNING: could not refresh BM unit list' . ($@ ? ": $@" : '') . '; using cached copy') }
    }
    my $rows = read_gz_json($path) or die "No BM unit reference data at $path (run with fetching enabled)\n";
    my $names = load_names();
    my %u;
    for my $r (@$rows) {
        my $id = $r->{elexonBmUnit} // $r->{bmUnit} // next;
        my $ngc = $r->{nationalGridBmUnit};
        my ($elexon_name) = grep { defined && /\S/ } $r->{bmUnitName}, $ngc, $id;
        $u{$id} = {
            bm_unit  => $id,
            ngc      => $ngc,
            name     => $names->{$id} // (defined $ngc ? $names->{$ngc} : undef) // $elexon_name,
            fuel     => uc($r->{fuelType} // ''),
            party    => $r->{leadPartyName},
            capacity => $r->{generationCapacity},
        };
    }
    return \%u;
}

sub candidate_units {
    my $units = shift;
    return sort grep { $FUEL{ $units->{$_}{fuel} } } keys %$units;
}

# ---------------------------------------------------------------- fetching
# One settlement day = six small files plus a completion marker.
sub fetch_day {
    my ($d, $cands) = @_;
    my $dir = raw_dir($d);
    my @sp  = ([from => $d], [to => $d], [settlementPeriodFrom => 1], [settlementPeriodTo => 50]);
    my (%got, @missing);

    # Required: accepted offer volumes and indicative offer cashflows per unit.
    $got{boav}  = api_get("/balancing/settlement/acceptance/volumes/all/offer/$d");
    $got{ebocf} = api_get("/balancing/settlement/indicative/cashflows/all/offer/$d");
    $got{mid}   = api_get('/datasets/MID/stream', \@sp);
    $got{pn}    = fetch_units('PN', \@sp, $cands);

    # Optional: used for detail and to rule out genuine breakdowns.
    for my $opt (['boalf', sub { api_get('/datasets/BOALF/stream', \@sp) }],
                 ['mels',  sub { fetch_units('MELS', \@sp, $cands) }]) {
        my ($name, $code) = @$opt;
        $got{$name} = eval { $code->() };
        if (!$got{$name}) { chomp(my $e = $@ || 'no data'); logmsg("WARNING: $d $name: $e"); push @missing, $name; $got{$name} = [] }
    }

    write_gz_json("$dir/$_.json.gz", $got{$_}) for sort keys %got;
    write_json("$dir/_complete.json", {
        date       => $d,
        fetched_at => epoch2iso(time),
        rows       => { map { $_ => scalar @{ $got{$_} } } keys %got },
        missing    => \@missing,
        units      => scalar @$cands,
    });
    return \%got;
}

sub fetch_units {
    my ($ds, $sp, $cands) = @_;
    my @all;
    for (my $i = 0; $i < @$cands; $i += $OPT{batch}) {
        my @b = @$cands[$i .. min($i + $OPT{batch} - 1, $#$cands)];
        push @all, @{ api_get("/datasets/$ds/stream", [@$sp, map { [bmUnit => $_] } @b]) };
    }
    return \@all;
}

sub day_complete { -e raw_dir(shift) . '/_complete.json' }

# ---------------------------------------------------------------- analysis
sub params_hash {
    my %p = map { $_ => $OPT{$_} } qw(price_floor price_multiple min_drop_mw min_drop_frac lookback_hours min_mwh);
    $p{fuels}   = join ',', sort keys %FUEL;
    $p{version} = $ANALYSIS_VERSION;
    # Names are baked into the day files, so a changed names file re-analyses every day.
    return (md5_hex($JSON_C->encode(\%p) . $NAMES_DIGEST), \%p);
}

sub raw_signature {
    my @parts;
    for my $d (@_) {
        my $dir = raw_dir($d);
        for my $f (qw(_complete.json pn.json.gz mels.json.gz boav.json.gz ebocf.json.gz mid.json.gz boalf.json.gz)) {
            my @st = stat("$dir/$f");
            push @parts, "$d/$f:" . (@st ? "$st[7]:$st[9]" : '-');
        }
    }
    return md5_hex(join '|', @parts);
}

# Turn piecewise-linear MW profiles (PN, MELS) into an average MW per half hour:
# { unit => { slot_epoch => avg_mw } }
sub level_slots {
    my $rows = shift;
    my %acc;
    for my $r (@$rows) {
        my $u  = $r->{bmUnit} // next;
        my $t0 = iso2epoch($r->{timeFrom}) // next;
        my $t1 = iso2epoch($r->{timeTo})   // next;
        next if $t1 <= $t0;
        my ($l0, $l1) = ($r->{levelFrom} // 0, $r->{levelTo} // 0);
        for (my $s = int($t0 / 1800) * 1800; $s < $t1; $s += 1800) {
            my $a = max($s, $t0);
            my $b = min($s + 1800, $t1);
            next if $b <= $a;
            my $la = $l0 + ($l1 - $l0) * ($a - $t0) / ($t1 - $t0);
            my $lb = $l0 + ($l1 - $l0) * ($b - $t0) / ($t1 - $t0);
            my $c  = $acc{$u}{$s} //= [0, 0];
            $c->[0] += ($la + $lb) / 2 * ($b - $a);
            $c->[1] += $b - $a;
        }
    }
    my %avg;
    for my $u (keys %acc) {
        for my $s (keys %{ $acc{$u} }) {
            my ($int, $cov) = @{ $acc{$u}{$s} };
            $avg{$u}{$s} = $int / $cov if $cov > 0;
        }
    }
    return \%avg;
}

my %SLOT_CACHE;    # date => { pn => ..., mel => ... }; holds at most a few days

sub day_levels {
    my $d = shift;
    return $SLOT_CACHE{$d} if $SLOT_CACHE{$d};
    my $dir = raw_dir($d);
    return unless -e "$dir/_complete.json";
    my $lv = {
        pn  => level_slots(read_gz_json("$dir/pn.json.gz")   || []),
        mel => level_slots(read_gz_json("$dir/mels.json.gz") || []),
    };
    my @keep = sort keys %SLOT_CACHE;
    delete $SLOT_CACHE{ shift @keep } while @keep >= 3;
    return $SLOT_CACHE{$d} = $lv;
}

sub r2 { defined $_[0] ? 0 + sprintf('%.2f', $_[0]) : undef }
sub r0 { defined $_[0] ? 0 + sprintf('%.0f', $_[0]) : undef }

sub analyse_day {
    my ($d, $units, $party_units) = @_;
    my $dir   = raw_dir($d);
    my $prev  = date_add($d, -1);
    my $lv    = day_levels($d);
    my $lvp   = day_complete($prev) ? day_levels($prev) : undef;
    my @slots = day_slots($d);
    my $L     = int($OPT{lookback_hours} * 2 + 0.5);

    my $level = sub {    # avg MW for unit at slot, looking in today then yesterday
        my ($kind, $u, $s) = @_;
        my $v = $lv->{$kind}{$u}{$s};
        $v = $lvp->{$kind}{$u}{$s} if !defined $v && $lvp;
        return $v;
    };

    # How much available capacity has this unit taken out of its schedule?
    # Withdrawn = fall in Physical Notification versus the recent running level,
    # capped at the headroom it still declares available (MEL - PN), so a
    # genuine breakdown (MEL falls too) does not count.
    my %wcache;
    my $withdrawn = sub {
        my ($u, $s) = @_;
        return $wcache{"$u|$s"} //= do {
            my $pn = $level->('pn', $u, $s);
            my $running;
            for my $k (1 .. $L) {
                my $v = $level->('pn', $u, $s - 1800 * $k);
                $running = $v if defined $v && (!defined $running || $v > $running);
            }
            my $mel = $level->('mel', $u, $s);
            my $res = { pn => $pn, running => $running, mel => $mel, mw => 0 };
            if (defined $pn && defined $running) {
                my $drop = $running - $pn;
                if ($drop >= max($OPT{min_drop_mw}, $OPT{min_drop_frac} * $running)) {
                    $res->{mw} = defined $mel ? max(0, min($drop, $mel - $pn)) : $drop;
                    $res->{mel_missing} = 1 unless defined $mel;
                }
            }
            $res;
        };
    };

    # Market reference price per settlement period (APX index, else any with volume).
    my (%mid, @midv);
    for my $r (@{ read_gz_json("$dir/mid.json.gz") || [] }) {
        next if $r->{settlementDate} && $r->{settlementDate} ne $d;
        next unless ($r->{volume} // 0) > 0;
        my $sp = $r->{settlementPeriod} // next;
        my $pr = ($r->{dataProvider} // '') eq 'APXMIDP' ? 2 : 1;
        next if $mid{$sp} && $mid{$sp}[1] > $pr;
        $mid{$sp} = [$r->{price}, $pr];
    }
    %mid  = map { $_ => $mid{$_}[0] } keys %mid;
    @midv = values %mid;
    my $mid_day = @midv ? sum0(@midv) / @midv : undef;

    # Accepted offers: volume (BOAV) and money (EBOCF) per unit per period.
    my (%vol, %cash, %acc_ids, %row_party);
    for my $r (@{ read_gz_json("$dir/boav.json.gz") || [] }) {
        next if $r->{settlementDate} && $r->{settlementDate} ne $d;
        my ($u, $sp) = ($r->{bmUnit} // next, $r->{settlementPeriod} // next);
        my $v = $r->{totalVolumeAccepted} // 0;
        next unless $v > 0;
        $vol{$u}{$sp} += $v;
        push @{ $acc_ids{$u}{$sp} }, $r->{acceptanceId} if defined $r->{acceptanceId};
        $row_party{$u} //= $r->{leadPartyName};
    }
    for my $r (@{ read_gz_json("$dir/ebocf.json.gz") || [] }) {
        next if $r->{settlementDate} && $r->{settlementDate} ne $d;
        my ($u, $sp) = ($r->{bmUnit} // next, $r->{settlementPeriod} // next);
        $cash{$u}{$sp} += $r->{totalCashflow} // 0;
        $row_party{$u} //= $r->{leadPartyName};
    }

    # Acceptance details (constraint flag, when NESO accepted).
    my %acc;
    for my $r (@{ read_gz_json("$dir/boalf.json.gz") || [] }) {
        my $n = $r->{acceptanceNumber} // next;
        my $a = $acc{$n} //= { so => 0 };
        $a->{so} ||= $r->{soFlag} ? 1 : 0;
        my $t = $r->{acceptanceTime};
        $a->{time} = $t if $t && (!$a->{time} || $t lt $a->{time});
    }

    my $party_of = sub { my $u = shift; $units->{$u}{party} // $row_party{$u} // 'Unknown' };

    # Why a high-priced offer was not matched to withdrawn capacity.
    my $why = sub {
        my ($u, $s) = @_;
        my $w = $withdrawn->($u, $s);
        return 'no_schedule_data' unless defined $w->{pn};
        return 'not_running_before' if !defined $w->{running} || $w->{running} < $OPT{min_drop_mw};
        return 'no_significant_drop'
          if $w->{running} - $w->{pn} < max($OPT{min_drop_mw}, $OPT{min_drop_frac} * $w->{running});
        return 'capacity_unavailable';
    };

    # Find high-priced accepted offers on candidate units. Offers above the
    # price floor that fail only the market-multiple test are near misses.
    my (%high, %miss, $high_mwh, $high_gbp);
    for my $u (keys %vol) {
        next unless $units->{$u} && $FUEL{ $units->{$u}{fuel} };
        for my $sp (keys %{ $vol{$u} }) {
            my $v = $vol{$u}{$sp};
            next unless $v >= 0.5 && defined $cash{$u}{$sp};
            my $price = $cash{$u}{$sp} / $v;
            my $m     = $mid{$sp};
            next unless $price >= $OPT{price_floor};
            if (defined $m && $m > 0 && $price < $OPT{price_multiple} * $m) {
                $miss{$u}{$sp} = { reason => 'price_near_market', vol => $v, price => $price };
                next;
            }
            $high{$sp}{ $party_of->($u) }{$u} = { vol => $v, price => $price };
            $high_mwh += $v;
            $high_gbp += $cash{$u}{$sp};
        }
    }

    # Attribute each high-priced offer to capacity withdrawn by the same unit
    # (self) or, failing that, by sister units of the same lead party (portfolio).
    my %flag;    # unit => sp => detail
    for my $sp (keys %high) {
        my $s = $slots[$sp - 1] // next;
        for my $party (keys %{ $high{$sp} }) {
            my $paid    = $high{$sp}{$party};
            my %members = map { $_ => 1 } @{ $party_units->{$party} || [] }, keys %$paid;
            my (%left, %need, %self, $pool);
            for my $v (keys %members) {
                my $w     = $withdrawn->($v, $s);
                my $wmwh  = $w->{mw} * 0.5;
                my $offv  = $vol{$v}{$sp} // 0;
                $left{$v} = max(0, $wmwh - $offv);
                $pool    += $left{$v};
                if ($paid->{$v}) {
                    $self{$v} = min($paid->{$v}{vol}, $wmwh);
                    $need{$v} = $paid->{$v}{vol} - $self{$v};
                }
            }
            my $need_total = sum0(values %need);
            my $scale      = $need_total > 0 ? min(1, ($pool // 0) / $need_total) : 0;
            for my $u (keys %$paid) {
                my $port = $need{$u} * $scale;
                my $attr = $self{$u} + $port;
                if ($attr < 0.5) {
                    $miss{$u}{$sp} = { reason => $why->($u, $s), vol => $paid->{$u}{vol},
                                       price => $paid->{$u}{price}, sister_mwh => ($pool // 0) - $left{$u} };
                    next;
                }
                my $w = $withdrawn->($u, $s);
                my $m = $mid{$sp} // $mid_day;
                my @sib = map { { bm_unit => $_, name => $units->{$_}{name}, withdrawn_mw => r0($withdrawn->($_, $s)->{mw}) } }
                          grep { $_ ne $u && $left{$_} > 0 } sort keys %left;
                $flag{$u}{$sp} = {
                    sp             => $sp + 0,
                    start          => epoch2iso($s),
                    scheduled_mw   => r0($w->{pn}),
                    running_mw     => r0($w->{running}),
                    available_mw   => r0($w->{mel}),
                    withdrawn_mw   => r0($w->{mw}),
                    offer_mwh      => r2($paid->{$u}{vol}),
                    offer_price    => r2($paid->{$u}{price}),
                    market_price   => r2($m),
                    self_mwh       => r2($self{$u}),
                    portfolio_mwh  => r2($port),
                    paid_gbp       => r0($attr * $paid->{$u}{price}),
                    excess_gbp     => r0(defined $m ? $attr * ($paid->{$u}{price} - max(0, $m)) : 0),
                    acceptances    => [sort { $a <=> $b } @{ $acc_ids{$u}{$sp} || [] }],
                    siblings       => \@sib,
                    ($w->{mel_missing} ? (availability_unknown => \1) : ()),
                };
            }
        }
    }

    # Merge consecutive flagged periods into episodes.
    my @episodes;
    for my $u (sort keys %flag) {
        my @sps = sort { $a <=> $b } keys %{ $flag{$u} };
        my @groups;
        for my $sp (@sps) {
            if (@groups && $groups[-1][-1] == $sp - 1) { push @{ $groups[-1] }, $sp }
            else { push @groups, [$sp] }
        }
        for my $g (@groups) {
            my @p    = map { $flag{$u}{$_} } @$g;
            my $attr = sum0(map { $_->{self_mwh} + $_->{portfolio_mwh} } @p);
            if ($attr < $OPT{min_mwh}) {
                $miss{$u}{ $_->{sp} } = { reason => 'too_small', vol => $_->{offer_mwh}, price => $_->{offer_price} } for @p;
                next;
            }
            my $selfm = sum0(map { $_->{self_mwh} } @p);
            my $portm = sum0(map { $_->{portfolio_mwh} } @p);
            my %sib;
            for my $sb (map { @{ $_->{siblings} } } @p) {
                my $x = $sib{ $sb->{bm_unit} } //= { %$sb, withdrawn_mw => 0 };
                $x->{withdrawn_mw} = max($x->{withdrawn_mw}, $sb->{withdrawn_mw});
            }
            my @accs = map { @{ $_->{acceptances} } } @p;
            my %seen;
            @accs = grep { !$seen{$_}++ } @accs;
            my @mids = grep { defined } map { $_->{market_price} } @p;
            my $offer = sum0(map { $_->{offer_mwh} } @p);
            my $info  = $units->{$u} || {};
            # Earliest acceptance time, or undef. (A list slice of an empty list is an
            # empty list, which inside the hash below would shift every later field.)
            my ($first_acc) = sort { $a cmp $b } grep { defined } map { $acc{$_} ? $acc{$_}{time} : undef } @accs;
            # Whole-day profiles for charts: this unit, and the sister unit that withdrew most.
            my @prof = map {
                my ($i, $s) = ($_, $slots[$_]);
                { sp => $i + 1, start => epoch2iso($s), scheduled_mw => r0($level->('pn', $u, $s)),
                  available_mw => r0($level->('mel', $u, $s)), offer_mwh => r2($vol{$u}{ $i + 1 } // 0),
                  market_price => r2($mid{ $i + 1 }), flagged => $flag{$u}{ $i + 1 } ? \1 : \0 }
            } 0 .. $#slots;
            my ($top) = sort { $b->{withdrawn_mw} <=> $a->{withdrawn_mw} || $a->{bm_unit} cmp $b->{bm_unit} } values %sib;
            my $sibprof = $top ? {
                bm_unit => $top->{bm_unit}, name => $top->{name},
                periods => [map { { sp => $_ + 1, scheduled_mw => r0($level->('pn', $top->{bm_unit}, $slots[$_])),
                                    available_mw => r0($level->('mel', $top->{bm_unit}, $slots[$_])) } } 0 .. $#slots],
            } : undef;
            push @episodes, {
                id                 => "$d:$u:$g->[0]",
                date               => $d,
                bm_unit            => $u,
                ngc_bm_unit        => $info->{ngc},
                name               => $info->{name} // $u,
                fuel               => $info->{fuel},
                lead_party         => $party_of->($u),
                type               => ($selfm >= 0.5 && $portm >= 0.5) ? 'self+portfolio' : $selfm >= 0.5 ? 'self' : 'portfolio',
                start              => $p[0]{start},
                end                => epoch2iso(iso2epoch($p[-1]{start}) + 1800),
                settlement_periods => [$g->[0], $g->[-1]],
                running_mw         => max(map { $_->{running_mw} // 0 } @p),
                min_scheduled_mw   => min(map { $_->{scheduled_mw} // 0 } @p),
                offer_mwh          => r2($offer),
                attributable_mwh   => r2($attr),
                self_mwh           => r2($selfm),
                portfolio_mwh      => r2($portm),
                avg_offer_price    => r2($offer > 0 ? sum0(map { $_->{offer_mwh} * $_->{offer_price} } @p) / $offer : undef),
                max_offer_price    => r2(max(map { $_->{offer_price} } @p)),
                avg_market_price   => r2(@mids ? sum0(@mids) / @mids : undef),
                paid_gbp           => r0(sum0(map { $_->{paid_gbp} } @p)),
                excess_gbp         => r0(sum0(map { $_->{excess_gbp} } @p)),
                constraint_flagged => (grep { $acc{$_} && $acc{$_}{so} } @accs) ? \1 : \0,
                first_accepted_at  => $first_acc,
                acceptances        => \@accs,
                withdrawn_siblings => [sort { $b->{withdrawn_mw} <=> $a->{withdrawn_mw} } values %sib],
                periods            => \@p,
                profile            => \@prof,
                sibling_profile    => $sibprof,
            };
        }
    }
    @episodes = sort { $b->{excess_gbp} <=> $a->{excess_gbp} } @episodes;

    # Near misses: high-priced offers that were not flagged, grouped like episodes.
    my @near;
    for my $u (sort keys %miss) {
        my @groups;
        for my $sp (sort { $a <=> $b } keys %{ $miss{$u} }) {
            if (@groups && $groups[-1][-1] == $sp - 1) { push @{ $groups[-1] }, $sp }
            else { push @groups, [$sp] }
        }
        my $info = $units->{$u} || {};
        for my $g (@groups) {
            my (@p, %why);
            for my $sp (@$g) {
                my $x = $miss{$u}{$sp};
                my $s = $slots[$sp - 1] // next;
                my $w = $withdrawn->($u, $s);
                my $m = $mid{$sp} // $mid_day;
                $why{ $x->{reason} }++;
                push @p, {
                    sp                   => $sp + 0,
                    start                => epoch2iso($s),
                    reason               => $x->{reason},
                    offer_mwh            => r2($x->{vol}),
                    offer_price          => r2($x->{price}),
                    market_price         => r2($m),
                    scheduled_mw         => r0($w->{pn}),
                    running_mw           => r0($w->{running}),
                    available_mw         => r0($w->{mel}),
                    (defined $x->{sister_mwh} ? (sister_withdrawn_mwh => r2($x->{sister_mwh})) : ()),
                    paid_gbp             => r0($x->{vol} * $x->{price}),
                    premium_gbp          => r0(defined $m ? $x->{vol} * ($x->{price} - max(0, $m)) : 0),
                    acceptances          => [sort { $a <=> $b } @{ $acc_ids{$u}{$sp} || [] }],
                };
            }
            next unless @p;
            my @order = sort { $why{$b} <=> $why{$a} || $a cmp $b } keys %why;
            my $offer = sum0(map { $_->{offer_mwh} } @p);
            my @mids  = grep { defined } map { $_->{market_price} } @p;
            push @near, {
                id                 => "$d:$u:$g->[0]",
                date               => $d,
                bm_unit            => $u,
                ngc_bm_unit        => $info->{ngc},
                name               => $info->{name} // $u,
                fuel               => $info->{fuel},
                lead_party         => $party_of->($u),
                reason             => $order[0],
                reasons            => \%why,
                start              => $p[0]{start},
                end                => epoch2iso(iso2epoch($p[-1]{start}) + 1800),
                settlement_periods => [$p[0]{sp}, $p[-1]{sp}],
                offer_mwh          => r2($offer),
                avg_offer_price    => r2($offer > 0 ? sum0(map { $_->{offer_mwh} * $_->{offer_price} } @p) / $offer : undef),
                max_offer_price    => r2(max(map { $_->{offer_price} } @p)),
                avg_market_price   => r2(@mids ? sum0(@mids) / @mids : undef),
                paid_gbp           => r0(sum0(map { $_->{paid_gbp} } @p)),
                premium_gbp        => r0(sum0(map { $_->{premium_gbp} } @p)),
                periods            => \@p,
            };
        }
    }
    @near = sort { $b->{paid_gbp} <=> $a->{paid_gbp} } @near;

    my $complete = read_json("$dir/_complete.json") || {};
    return {
        date     => $d,
        summary  => {
            episodes              => scalar @episodes,
            excess_gbp            => r0(sum0(map { $_->{excess_gbp} } @episodes)),
            paid_gbp              => r0(sum0(map { $_->{paid_gbp} } @episodes)),
            attributable_mwh      => r2(sum0(map { $_->{attributable_mwh} } @episodes)),
            high_price_offer_mwh  => r2($high_mwh // 0),
            high_price_offer_gbp  => r0($high_gbp // 0),
            avg_market_price      => r2($mid_day),
            near_misses           => scalar @near,
            near_miss_paid_gbp    => r0(sum0(map { $_->{paid_gbp} } @near)),
        },
        data_quality => {
            previous_day_available => $lvp ? \1 : \0,
            missing_datasets       => $complete->{missing} || [],
        },
        episodes    => \@episodes,
        near_misses => \@near,
    };
}

my %NEAR_MISS_REASONS = (
    price_near_market    => 'Offer was above the price floor but not far enough above the market price.',
    not_running_before   => 'Unit was not running in the lookback window, so it had no capacity to withdraw, and no sister unit had withdrawn any.',
    no_significant_drop  => 'Unit was running but did not cut its scheduled output by enough, and no sister unit had withdrawn capacity.',
    capacity_unavailable => 'Unit cut its schedule but its declared availability fell too, which looks like a breakdown or limit rather than a choice.',
    no_schedule_data     => 'No Physical Notification data for the unit at that time.',
    too_small            => 'Matched withdrawn capacity, but the episode was below the minimum size.',
);

sub incident_path { my $d = shift; "$OPT{out}/incidents/" . substr($d, 0, 4) . "/$d.json" }

# ---------------------------------------------------------------- aggregation
sub leaderboard {
    my ($eps) = @_;
    my %b;
    for my $e (@$eps) {
        my $p = $b{ $e->{lead_party} } //= { lead_party => $e->{lead_party}, units => {}, days => {}, episodes => [] };
        $p->{$_} += $e->{$_} for qw(excess_gbp paid_gbp attributable_mwh self_mwh portfolio_mwh);
        $p->{episode_count}++;
        $p->{days}{ $e->{date} } = 1;
        my $u = $p->{units}{ $e->{bm_unit} } //= { map { $_ => $e->{$_} } qw(bm_unit ngc_bm_unit name fuel) };
        $u->{$_} += $e->{$_} for qw(excess_gbp paid_gbp attributable_mwh);
        $u->{episode_count}++;
        $u->{max_offer_price} = max($u->{max_offer_price} // 0, $e->{max_offer_price} // 0);
        push @{ $p->{episodes} }, $e;
    }
    my @list;
    for my $p (values %b) {
        my @days = sort keys %{ $p->{days} };
        my @top  = (sort { $b->{excess_gbp} <=> $a->{excess_gbp} } @{ $p->{episodes} })[0 .. min(4, $#{ $p->{episodes} })];
        push @list, {
            lead_party       => $p->{lead_party},
            excess_gbp       => r0($p->{excess_gbp}),
            paid_gbp         => r0($p->{paid_gbp}),
            attributable_mwh => r2($p->{attributable_mwh}),
            self_mwh         => r2($p->{self_mwh}),
            portfolio_mwh    => r2($p->{portfolio_mwh}),
            episode_count    => $p->{episode_count},
            day_count        => scalar @days,
            first_seen       => $days[0],
            last_seen        => $days[-1],
            units            => [map { $_->{excess_gbp} = r0($_->{excess_gbp}); $_->{paid_gbp} = r0($_->{paid_gbp});
                                       $_->{attributable_mwh} = r2($_->{attributable_mwh}); $_ }
                                 sort { $b->{excess_gbp} <=> $a->{excess_gbp} } values %{ $p->{units} }],
            top_episodes     => [map { episode_ref($_) } @top],
        };
    }
    @list = sort { $b->{excess_gbp} <=> $a->{excess_gbp} } @list;
    $list[$_]{rank} = $_ + 1 for 0 .. $#list;
    return \@list;
}

sub episode_ref {
    my $e = shift;
    return { (map { $_ => $e->{$_} } qw(id date bm_unit name lead_party type start end attributable_mwh
                                        avg_offer_price max_offer_price avg_market_price paid_gbp excess_gbp
                                        constraint_flagged)),
             file => 'incidents/' . substr($e->{date}, 0, 4) . "/$e->{date}.json" };
}

sub near_ref {
    my $e = shift;
    return { (map { $_ => $e->{$_} } qw(id date bm_unit name lead_party reason start end offer_mwh
                                        avg_offer_price max_offer_price avg_market_price paid_gbp premium_gbp)),
             file => 'incidents/' . substr($e->{date}, 0, 4) . "/$e->{date}.json" };
}

sub aggregate {
    my ($days, $params) = @_;
    my (@eps, @near, @daily, @missing);
    for my $d (@$days) {
        my $inc = read_json(incident_path($d));
        if (!$inc) { push @missing, $d; next }
        push @eps, @{ $inc->{episodes} };
        push @near, @{ $inc->{near_misses} || [] };
        push @daily, { date => $d, file => 'incidents/' . substr($d, 0, 4) . "/$d.json", %{ $inc->{summary} } };
    }
    my $last   = $days->[-1];
    my $cut    = date_add($last, -$OPT{recent_days} + 1);
    my @recent = grep { $_->{date} ge $cut } @eps;
    my @recent_near = grep { $_->{date} ge $cut } @near;
    my %daily_by    = map { $_->{date} => $_ } @daily;

    # Year to date, and one leaderboard per calendar year from 2020.
    my $year     = substr($last, 0, 4);
    my $ytd_from = "$year-01-01";
    my @ytd      = grep { $_->{date} ge $ytd_from } @eps;
    my (%by_year, @years);
    for my $y (max(2020, substr($days->[0], 0, 4)) .. $year) {
        push @years, "$y";
        $by_year{$y} = leaderboard([grep { substr($_->{date}, 0, 4) eq $y } @eps]);
    }
    my $now    = epoch2iso(time);
    my %common = (generated_at => $now, attribution => $ATTRIBUTION, generator => "blackout-bandits.pl $VERSION");

    write_json("$OPT{out}/bandits.json", {
        %common,
        coverage => { from => $days->[0], to => $last, days_analysed => scalar @daily, days_missing => \@missing },
        method   => { %$params, description => method_text() },
        totals   => {
            episodes         => scalar @eps,
            excess_gbp       => r0(sum0(map { $_->{excess_gbp} } @eps)),
            paid_gbp         => r0(sum0(map { $_->{paid_gbp} } @eps)),
            attributable_mwh => r2(sum0(map { $_->{attributable_mwh} } @eps)),
        },
        bandits                => leaderboard(\@eps),
        recent_window          => { from => $cut, to => $last, days => $OPT{recent_days} },
        bandits_recent         => leaderboard(\@recent),
        recent_daily           => [map { my $x = $daily_by{$_}; { date => $_, excess_gbp => $x ? $x->{excess_gbp} : undef,
                                         episodes => $x ? $x->{episodes} : undef } } date_range($cut, $last)],
        ytd_window             => { from => $ytd_from, to => $last },
        bandits_ytd            => leaderboard(\@ytd),
        calendar_years         => \@years,
        bandits_by_year        => \%by_year,
        recent_episodes        => [map { episode_ref($_) } sort { $b->{start} cmp $a->{start} } @recent],
        near_miss_reasons      => \%NEAR_MISS_REASONS,
        recent_near_misses     => [map { near_ref($_) } sort { $b->{start} cmp $a->{start} } @recent_near],
    });
    write_json("$OPT{out}/daily.json", { %common, days => \@daily });
    return scalar @eps;
}

sub method_text {
    return join ' ',
      'For each half hour, finds offers accepted by NESO in the Balancing Mechanism on fossil/thermal units',
      "at or above GBP $OPT{price_floor}/MWh and at least $OPT{price_multiple}x the market index price.",
      'It then checks whether the same unit (self) or another unit with the same lead party (portfolio)',
      "had cut its own Physical Notification by at least $OPT{min_drop_mw} MW and $OPT{min_drop_frac} of its running level",
      "over the previous $OPT{lookback_hours} hours while still declaring that capacity available (Maximum Export Limit).",
      'Only the offer volume that refills such withdrawn capacity counts. excess_gbp = that volume x (offer price - market price).',
      'This flags a pattern in public data; it does not establish why a unit was scheduled down.';
}

# ---------------------------------------------------------------- main
make_path($OPT{data}, $OPT{out});
open my $lock, '>', "$OPT{data}/.lock" or die "lock: $!\n";
flock($lock, LOCK_EX | LOCK_NB) or die "Another run is in progress (lock on $OPT{data}/.lock)\n";

my $today     = strftime('%Y-%m-%d', localtime);
my $yesterday = date_add($today, -1);
my $to        = $OPT{to}   // $yesterday;
my $from      = '2020-01-01' ;# $OPT{from} // date_add($to, -int(365.25 * $OPT{years}) + 1);
die "--from must be on or before --to\n" if $from gt $to;
my @days = date_range($from, $to);

my $units = load_units();
my @cands = candidate_units($units);
logmsg(sprintf 'Range %s to %s (%d days); %d candidate units (%s)', $from, $to, scalar @days, scalar @cands, join(',', sort keys %FUEL));

if ($OPT{fetch}) {
    my $fresh = date_add($yesterday, -$OPT{refresh} + 1);
    my @todo  = grep { !day_complete($_) || $_ ge $fresh } reverse @days;    # newest first
    logmsg(scalar(@todo) . ' day(s) to fetch');
    my ($n, $fail) = (0, 0);
    for my $d (@todo) {
        $n++;
        my $ok = eval { fetch_day($d, \@cands); 1 };
        if ($ok) { logmsg("fetched $d ($n/" . scalar(@todo) . ')') }
        else     { $fail++; chomp(my $e = $@); logmsg("ERROR fetching $d: $e") }
    }
    logmsg("fetch done, $fail failure(s)") if @todo;
}

if ($OPT{analyse}) {
    my ($phash, $params) = params_hash();
    my %party_units;
    push @{ $party_units{ $units->{$_}{party} // 'Unknown' } }, $_ for @cands;
    my ($done, $skipped) = (0, 0);

    my $prev = eval { read_json("$OPT{out}/bandits.json") };
    my $pn   = $prev && $prev->{totals} ? $prev->{totals}{episodes} : undef;
    logmsg(defined $pn ? "previous $OPT{out}/bandits.json ($pn episodes)" : "no previous $OPT{out}/bandits.json");

    for my $d (@days) {
        next unless day_complete($d);
        my $sig  = md5_hex($phash . raw_signature($d, date_add($d, -1)));
        my $path = incident_path($d);
        if (!$OPT{reanalyse} && -e $path) {
            my $old = eval { read_json($path) };
            if ($old && ($old->{signature} // '') eq $sig) { $skipped++; next }
        }
        my $res = analyse_day($d, $units, \%party_units);
        $res->{signature}    = $sig;
        $res->{generated_at} = epoch2iso(time);
        $res->{attribution}  = $ATTRIBUTION;
        write_json($path, $res);
        $done++;
        debug("analysed $d: $res->{summary}{episodes} episode(s)");
    }
    logmsg("analysed $done day(s), $skipped unchanged");
    my $n = aggregate([grep { -e incident_path($_) } @days], $params);
    logmsg("wrote $OPT{out}/bandits.json ($n episodes)");
}

exit 0;

__END__

=head1 NAME

blackout-bandits.pl - flag GB power units that withdraw capacity, then get paid
high Balancing Mechanism prices to supply it

=head1 SYNOPSIS

  perl blackout-bandits.pl [options]

  # first run: backfills 3 years (newest first), then analyses
  perl blackout-bandits.pl --data /srv/bb/data --out /srv/bb/www/data

  # daily cron, after 06:00 UK time
  15 7 * * *  perl /srv/bb/blackout-bandits.pl --quiet --data /srv/bb/data --out /srv/bb/www/data

 Fetching
   --data DIR          raw data folder (default ./data)
   --out DIR           JSON output folder the website reads (default ./out)
   --years N           history to keep in range (default 3)
   --from/--to DATE    explicit range (YYYY-MM-DD, UK settlement dates)
   --refresh N         always re-fetch the last N days (default 2)
   --delay SECS        pause between API requests (default 0.3)
   --curl / --no-curl  force or forbid curl for HTTPS (default: curl if
                       IO::Socket::SSL is missing)
   --no-fetch          analyse what is already on disk
   --no-analyse        fetch only

 Detection
   --fuels LIST        unit fuel types to examine (default CCGT,OCGT,COAL,OIL,BIOMASS,GAS)
   --price-floor GBP   minimum offer price (default 250)
   --price-multiple X  minimum multiple of market index price (default 2.5)
   --min-drop-mw MW    minimum fall in scheduled output (default 50)
   --min-drop-frac F   ...and as a fraction of the running level (default 0.3)
   --lookback-hours H  window for "running level" (default 6)
   --min-mwh MWh       smallest episode reported (default 5)
   --recent-days N     window for the "recent" leaderboard (default 90)
   --names FILE        display names for units (default DATA/unit-names.csv)
   --reanalyse         ignore cached per-day results

   --verbose, --quiet, --help, --man

=head1 DATA FETCHED

From the Elexon Insights API (no key needed), one folder per UK settlement day
under F<DATA/raw/YYYY/YYYY-MM-DD/>, gzipped JSON exactly as returned:

  boav.json.gz   accepted offer volumes per unit/acceptance  /balancing/settlement/acceptance/volumes/all/offer/{date}
  ebocf.json.gz  indicative offer cashflows per unit/period   /balancing/settlement/indicative/cashflows/all/offer/{date}
  mid.json.gz    market index price per period                /datasets/MID/stream
  pn.json.gz     Physical Notifications (scheduled output)    /datasets/PN/stream   (candidate units only)
  mels.json.gz   Maximum Export Limits (declared available)   /datasets/MELS/stream (candidate units only)
  boalf.json.gz  acceptance timings and SO (constraint) flags /datasets/BOALF/stream
  _complete.json fetch marker

plus F<DATA/reference/bmunits.json.gz> (unit names, fuel types, lead parties).
A day with a marker is not fetched again unless it falls within --refresh.
A first run is roughly 1,100 days x ~16 requests; it can be stopped and
restarted at any point.

=head1 UNIT NAMES

Elexon's unit list has no name for some units, so they appear by code
(e.g. C<T_RYHPS-1>). Put display names in F<DATA/unit-names.csv> (or the
file given by --names), one per line:

  # unit,name   (Elexon ID or National Grid ID; lines starting # are ignored)
  T_RYHPS-1,Rye House
  CNQPS-1,Connah's Quay 1

A name here wins over Elexon's. Changing the file re-analyses all days on the
next run (no re-download), because names are written into the day files.

=head1 METHOD

A unit is "withdrawn" in a half hour when its Physical Notification (what it
tells NESO it will generate) has fallen by at least --min-drop-mw and
--min-drop-frac below its highest level in the previous --lookback-hours,
while its Maximum Export Limit says the capacity is still available. The
withdrawn amount is capped at MEL minus PN, so breakdowns are excluded.

An offer is "high-priced" when its average accepted price (cashflow / volume)
is at least --price-floor and at least --price-multiple times the market
index price for that period.

Each high-priced offer is matched first against capacity the same unit
withdrew (type C<self>), then against capacity withdrawn by other units with
the same lead party that was not itself bought back (type C<portfolio>).
Only the matched volume counts. C<excess_gbp> is matched volume times
(offer price minus market price).

Consecutive flagged half hours on a unit form an episode.

This finds a pattern in public data. It cannot see contracts, technical
constraints or why a unit was scheduled down, so treat the output as leads,
not findings.

=head1 OUTPUT

F<OUT/bandits.json>

  generated_at, attribution, generator
  coverage        { from, to, days_analysed, days_missing[] }
  method          { thresholds..., description }
  totals          { episodes, excess_gbp, paid_gbp, attributable_mwh }
  bandits[]       ranked by excess_gbp:
                  { rank, lead_party, excess_gbp, paid_gbp, attributable_mwh,
                    self_mwh, portfolio_mwh, episode_count, day_count,
                    first_seen, last_seen,
                    units[] { bm_unit, ngc_bm_unit, name, fuel, excess_gbp,
                              paid_gbp, attributable_mwh, episode_count,
                              max_offer_price },
                    top_episodes[] (episode refs) }
  recent_window   { from, to, days }
  bandits_recent[] same shape, last --recent-days only
  recent_daily[]  one per day of the recent window, oldest first:
                  { date, excess_gbp, episodes } (null if the day is missing)
  ytd_window      { from (1 January of the last day's year), to }
  bandits_ytd[]   same shape, year to date
  calendar_years[] years with a leaderboard, "2020" onwards, oldest first
  bandits_by_year { "2020": [...], ... } same shape, one per calendar year
  recent_episodes[] episode refs, newest first
  near_miss_reasons { reason_code => plain-English explanation }
  recent_near_misses[] near-miss refs, newest first

  near-miss ref: { id, date, bm_unit, name, lead_party, reason, start, end,
                   offer_mwh, avg_offer_price, max_offer_price,
                   avg_market_price, paid_gbp, premium_gbp, file }

  episode ref: { id, date, bm_unit, name, lead_party, type, start, end,
                 attributable_mwh, avg_offer_price, max_offer_price,
                 avg_market_price, paid_gbp, excess_gbp, constraint_flagged,
                 file }

F<OUT/daily.json>: C<days[]> of { date, file, episodes, excess_gbp, paid_gbp,
attributable_mwh, high_price_offer_mwh, high_price_offer_gbp, avg_market_price }.

F<OUT/incidents/YYYY/YYYY-MM-DD.json>: full detail for one day:
C<summary>, C<data_quality>, and C<episodes[]> with every field of an episode
ref plus C<running_mw>, C<min_scheduled_mw>, C<offer_mwh>, C<self_mwh>,
C<portfolio_mwh>, C<first_accepted_at>, C<acceptances[]>,
C<withdrawn_siblings[]> and C<periods[]> (one row per half hour:
C<sp, start, scheduled_mw, running_mw, available_mw, withdrawn_mw, offer_mwh,
offer_price, market_price, self_mwh, portfolio_mwh, paid_gbp, excess_gbp,
acceptances, siblings>), C<profile[]> (every half hour of the day for this
unit: C<sp, start, scheduled_mw, available_mw, offer_mwh, market_price, flagged>) and
C<sibling_profile> (null, or C<{bm_unit, name, periods[]}> with
C<sp, scheduled_mw, available_mw> for the sister unit that withdrew most).

The same file has C<near_misses[]>: every high-priced offer (above
--price-floor) on a candidate unit that was not flagged, grouped into
consecutive half hours per unit, with the near-miss ref fields plus
C<reasons> (count per reason code) and C<periods[]> (C<sp, start, reason,
offer_mwh, offer_price, market_price, scheduled_mw, running_mw,
available_mw, sister_withdrawn_mwh, paid_gbp, premium_gbp, acceptances>).
Reason codes: C<price_near_market>, C<not_running_before>,
C<no_significant_drop>, C<capacity_unavailable>, C<no_schedule_data>,
C<too_small>. C<premium_gbp> is volume x (offer price - market price).

All times are UTC ISO 8601; money in GBP; energy in MWh.

=head1 REQUIREMENTS

Perl 5.14+ with core modules only. HTTPS needs either IO::Socket::SSL or the
C<curl> command. Installing Cpanel::JSON::XS makes the backfill much faster.

Data licence: reuse with the attribution C<Contains BMRS data (c) Elexon
Limited copyright and database right>, which is written into every output file.

=cut
