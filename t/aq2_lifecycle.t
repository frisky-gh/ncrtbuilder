use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin;
use IPC::Open3;
use Symbol qw(gensym);
use JSON::XS;
use POSIX qw(strftime);

my $root = "$FindBin::Bin/..";
my $script = "$root/plugins/ncrtmaster_aq2";
local $ENV{PERL5LIB} = join ':',
	"$root/plugins/ncrtmaster_aq2.d/lib/perl5",
	"$root/plugins/ncrtbuild_mastertype_docker.d/lib/perl5",
	($ENV{PERL5LIB} // ());

my $tmp = tempdir(CLEANUP => 1);
my $conf = "$tmp/conf";
my $work = "$tmp/work";
make_path("$conf/session", "$work/aq2_event_history", "$work/aq2_session_state");
my $json = JSON::XS->new->utf8;
my $info_path = "$work/aq2_session_info.ndjson";
my $now = time;

sub write_file {
	my ($path, $contents) = @_;
	open my $h, '>', $path or die "$path: $!";
	print $h $contents or die "$path: $!";
	close $h or die "$path: $!";
}

sub read_file {
	my ($path) = @_;
	open my $h, '<', $path or die "$path: $!";
	my $contents = do { local $/; <$h> };
	close $h or die "$path: $!";
	return $contents;
}

sub run_command {
	my (@command) = @_;
	my $err = gensym;
	my $pid = open3(undef, my $out, $err, @command);
	my $stdout = do { local $/; <$out> // '' };
	my $stderr = do { local $/; <$err> // '' };
	waitpid $pid, 0;
	return ($? >> 8, $stdout, $stderr);
}

sub aq2 {
	return run_command($^X, $script, $conf, $work, @_);
}

sub records {
	my %records;
	foreach my $line ( split /\n/, read_file($info_path) ){
		my $record = $json->decode($line);
		$records{$record->{uuid}} = $record;
	}
	return \%records;
}

sub save_records {
	my ($records) = @_;
	write_file($info_path, join '', map { $json->encode($records->{$_}) . "\n" } sort keys %$records);
}

sub snapshot {
	my ($group, $when, $state) = @_;
	my $dir = "$work/aq2_event_history/$group";
	make_path($dir);
	my $date = strftime('%Y-%m-%d', localtime $when);
	my $record = {
		unixtime => $when,
		timestamp => strftime('%Y-%m-%d_%H:%M:%S', localtime $when),
		events => { host_events => defined $state ? [{state => $state}] : [] },
	};
	write_file("$dir/$date.ndjson", $json->encode($record) . "\n");
}

write_file("$conf/session/aq2.reportrules", <<'RULES');
alert: .*
	DEBUG=0
	ALERT_INACTIVITY_TIMESPAN=1
	SESSION_RENAMING_TIMESPAN=1
	RENAMED_SESSION_RETENTION_TIMESPAN=1
	RESOLVED_SESSION_RETENTION_TIMESPAN=2
RULES

snapshot('group1', $now - 20, 'Warning');
my ($exit, $stdout, $stderr) = aq2('open_sessions');
is($exit, 0, "open succeeds: $stderr");
my $all = records();
is(scalar keys %$all, 1, 'open appends one session');
my ($first) = keys %$all;
is($all->{$first}{lifecycle}, 'active', 'new session is active');
is($all->{$first}{alert_started_unixtime}, $now - 20, 'alert start comes from history');
cmp_ok($all->{$first}{creation_unixtime}, '>=', $now, 'UUID creation time is actual creation time');

$all->{$first}{creation_unixtime} = $now - 120;
save_records($all);
($exit, $stdout, $stderr) = aq2('rename_sessions');
is($exit, 0, "rename succeeds: $stderr");
$all = records();
is($all->{$first}{lifecycle}, 'renamed', 'old UUID becomes renamed');
my $second = $all->{$first}{next_uuid};
ok(defined $second && exists $all->{$second}, 'renamed record points to new UUID');
is($all->{$second}{lifecycle}, 'active', 'new UUID is active');
is($all->{$second}{alert_started_unixtime}, $now - 20, 'alert start survives rename');
is($all->{$first}{creation_unixtime}, $now - 120, 'old UUID creation time is preserved');
ok(!exists $all->{$second}{prev_uuid}, 'new record does not contain previous UUID');

snapshot('group1', $now, undef);
$all->{$second}{creation_unixtime} = $now - 120;
save_records($all);
($exit, $stdout, $stderr) = aq2('rename_sessions');
is($exit, 0, "standalone rename succeeds: $stderr");
$all = records();
is($all->{$second}{lifecycle}, 'active', 'rename defers to resolution when both are due');
($exit, $stdout, $stderr) = aq2('resolve_sessions');
is($exit, 0, "resolve succeeds: $stderr");
$all = records();
is($all->{$second}{lifecycle}, 'resolved', 'inactive alert becomes resolved');
cmp_ok($all->{$second}{alert_resolved_unixtime}, '>=', $now, 'resolution time records decision time');
ok(!-e "$work/aq2_session_state/group1.json", 'resolved session is no longer current');

($exit, $stdout, $stderr) = aq2('show_sessions');
is($exit, 0, "listing succeeds: $stderr");
my @listed = sort map { /^(\S+) session$/ ? $1 : die "invalid listing: $_" } split /\n/, $stdout;
is_deeply(\@listed, [sort ($first, $second)], 'renamed and resolved UUIDs remain listed');
($exit, $stdout, $stderr) = aq2('close_sessions');
is($exit, 0, "close succeeds before expiration: $stderr");
is(scalar keys %{records()}, 2, 'unexpired sessions are retained');

$all = records();
$all->{$first}{renamed_unixtime} = $now - 120;
save_records($all);
($exit, $stdout, $stderr) = aq2('close_sessions');
is($exit, 0, "close succeeds for expired renamed UUID: $stderr");
$all = records();
ok(!exists $all->{$first} && exists $all->{$second}, 'only expired renamed UUID is deleted');
($exit, $stdout, $stderr) = aq2('info', $first);
isnt($exit, 0, 'deleted UUID cannot be retrieved');

snapshot('group1', $now, 'Critical');
($exit, $stdout, $stderr) = aq2('open_sessions');
is($exit, 0, "new alert opens after resolution: $stderr");
$all = records();
my ($third) = grep { $_ ne $second } keys %$all;
ok(defined $third && $all->{$third}{lifecycle} eq 'active', 'recurrence creates a new active UUID');
$all->{$second}{alert_resolved_unixtime} = $now - 70;
save_records($all);
($exit, $stdout, $stderr) = aq2('close_sessions');
is($exit, 0, "close respects resolved retention: $stderr");
ok(exists records()->{$second}, 'resolved retention is independent of renamed retention');
$all = records();
$all->{$second}{alert_resolved_unixtime} = $now - 180;
save_records($all);
($exit, $stdout, $stderr) = aq2('close_sessions');
is($exit, 0, "close succeeds for expired resolved UUID: $stderr");
$all = records();
ok(!exists $all->{$second} && exists $all->{$third}, 'close deletes expired resolved UUID but preserves active UUID');

snapshot('group1', $now, undef);
snapshot('group2', $now, 'Warning');
($exit, $stdout, $stderr) = aq2('open_sessions');
is($exit, 0, "second group opens: $stderr");
$all = records();
my ($fourth) = grep { $_ ne $third } keys %$all;
$all->{$third}{creation_unixtime} = $now - 120;
$all->{$fourth}{creation_unixtime} = $now - 120;
$all->{$first}{renamed_unixtime} = $now - 120;
$all->{$first}{uuid} = $first;
$all->{$first}{alertgroup} = 'group1';
$all->{$first}{lifecycle} = 'renamed';
$all->{$first}{next_uuid} = $third;
$all->{$first}{creation_unixtime} = $now - 300;
$all->{$first}{alert_started_unixtime} = $now - 300;
save_records($all);

my $harness = <<'PERL';
use strict;
use warnings;
no warnings 'once';
open my $h, '<', $ENV{AQ2_SCRIPT} or die $!;
my $source = do { local $/; <$h> };
close $h;
$source =~ s/\nopenlog "aq2\.log";\nif\( \$command eq "cron" \).*/\n1;\n/s
	or die "dispatch not found";
$0 = $ENV{AQ2_SCRIPT};
@ARGV = ($ENV{AQ2_CONF}, $ENV{AQ2_WORK}, 'cron');
my $loaded = eval $source;
die $@ if $@;
die "load failed" unless $loaded;
my $run = \&main::run_session_info_updates;
my $read = \&main::read_session_info_records;
my $write = \&main::write_session_info_records;
{
	no warnings 'redefine';
	local *main::subcmd_update_event_history = sub {};
	local *main::subcmd_cleanup_event_history = sub {};
	local *main::run_session_info_updates = sub {
		my ($reads, $writes) = (0, 0);
		local *main::read_session_info_records = sub { $reads++; $read->(@_) };
		local *main::write_session_info_records = sub { $writes++; $write->(@_) };
		$run->(@_);
		die "expected one read and one write; got $reads/$writes" unless $reads == 1 && $writes == 1;
	};
	main::subcmd_cron();
}
PERL
{
	local $ENV{AQ2_SCRIPT} = $script;
	local $ENV{AQ2_CONF} = $conf;
	local $ENV{AQ2_WORK} = $work;
	($exit, $stdout, $stderr) = run_command($^X, '-e', $harness);
}
is($exit, 0, "cron batches lifecycle updates: $stderr");
$all = records();
is($all->{$third}{lifecycle}, 'resolved', 'cron resolves before attempting rename');
is($all->{$fourth}{lifecycle}, 'renamed', 'cron renames another active session');
is($all->{$all->{$fourth}{next_uuid}}{lifecycle}, 'active', 'cron retains new active session');
ok(!exists $all->{$first}, 'cron closes expired session in the same batch');

my $before = read_file($info_path);
open my $h, '>>', $info_path or die $!;
print $h $json->encode({uuid => '00000000-0000-0000-0000-000000000001', alertgroup => 'legacy', lifecycle => 'pending_deletion'}), "\n";
close $h or die $!;
my $legacy = read_file($info_path);
($exit, $stdout, $stderr) = aq2('open_sessions');
isnt($exit, 0, 'legacy information prevents session updates');
like($stderr, qr/legacy session/, 'legacy failure is explained');
is(read_file($info_path), $legacy, 'legacy data is not modified');
write_file($info_path, $before);
write_file("$conf/session/aq2.reportrules", "alert: .*\n\tSESSION_CLOSING_TIMESPAN=30\n");
($exit, $stdout, $stderr) = aq2('resolve_sessions');
isnt($exit, 0, 'obsolete configuration is rejected');
like($stderr, qr/ALERT_INACTIVITY_TIMESPAN/, 'obsolete configuration error identifies replacement');

done_testing;
