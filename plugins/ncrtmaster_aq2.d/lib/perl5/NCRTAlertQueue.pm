#!/usr/bin/perl

package NCRTAlertQueue;

use Exporter import;
use Fcntl ':flock';

our @EXPORT = (
	"lock_following_steps",
	"unlock_previous_steps",

	"load_alertrules",
	"load_reportrules",
	"get_report_param",

	"list_alertgroups_with_history",
	"remove_event_history_for_alertgroup",

	"list_event_snapshots",
	"list_sorted_event_snapshots",
	"write_event_snapshot",
	"event_snapshot_has_events",
	"read_latest_event_snapshot",

	"read_alertid",
	"write_alertid",
	"remove_alertid",

	"sort_by_rules",
	"open_livestatus_socket",
	"load_and_group_events_by_alertgroup",
	"load_and_group_host_events_by_alertgroup",
	"load_and_group_service_events_by_alertgroup",

	"write_event_snapshots",
	"prune_event_history",
	"run_periodic_subcmd_if_due",
	"initialize_workdirs",
	"read_session_info",
	"read_session_info_records",
	"append_session_info_record",
	"write_session_info_records",
	"make_session_info_record",
	"list_session_uuids",

);
use strict;
use NCRTReportCommon;
use Carp::Always;
use Socket;
use Encode;
use JSON::XS;

our $JSON = JSON::XS->new->utf8;
our $LIVESTATUS_SOCKET = "/var/cache/naemon/live";

sub load_alertrules () {
	my @rules_of_host;
	my @rules_of_service;
	my @rules_of_perf;
	my %fixed_alertgroup;
	my $curr_entry;
	my $f = "$main::CONFDIR/session/aq2.alertrules";
	open my $h, '<', $f or do die "$f: cannot open, stopped";
	while( <$h> ){
		chomp;
		next if m"^\s*($|#)";

		if    ( m"^alert_of_(host|service|perf):\s+(\S.*)" ){
			my $type = $1;
			my $alertgroup = $2;
			unless( $alertgroup =~ m"<\w+>" ){ $fixed_alertgroup{$alertgroup} = 1; }
			$curr_entry = {
				"alertgroup" => $alertgroup,
				"conditions" => [],
			};
			if   ( $type eq "host" )   { push @rules_of_host, $curr_entry; }
			elsif( $type eq "service" ){ push @rules_of_service, $curr_entry; }
			elsif( $type eq "perf" )   { push @rules_of_perf, $curr_entry; }
			else		       { die "$f:$.: invalid word, stopped"; }
		}elsif( m"^\s*(\w+)(~|!~)\s+(\S.*)" ){
			my $op;
			if   ( $2 eq "~" ) { $op = "match"; }
			elsif( $2 eq "!~" ){ $op = "unmatch"; }
			else	       { die "$f:$.: invalid operator, stopped"; }
			push @{$$curr_entry{conditions}}, {
				"op" => $op,
				"name" => $1,
				"regexp" => qr"$3",
			};
		}else{
			die "$f:$.: illegal format, stopped";
		}
	}
	close $h;

	return \@rules_of_host, \@rules_of_service, \@rules_of_perf, [keys %fixed_alertgroup];
}

sub load_reportrules () {
	my @rules;
	my $curr_entry;
	my $f = "$main::CONFDIR/session/aq2.reportrules";
	open my $h, '<', $f or do die "$f: cannot open, stopped";
	while( <$h> ){
		chomp;
		next if m"^\s*($|#)";

		if    ( m"^alert:\s+(\S.*)" ){
			my $alertgroup = $1;
			$curr_entry = {
				"alertgroup" => $alertgroup,
				"alertgroup_regexp" => qr"^$alertgroup$",
				"param" => {},
			};
			push @rules, $curr_entry;

		}elsif( m"^\s*(\w+)=(.*)" ){
			die "$f:$.: rule entry without alert, stopped" unless defined $curr_entry;
			$$curr_entry{param}->{$1} = $2;

		}else{
			die "$f:$.: illegal format, stopped";
		}
	}
	close $h;

	return \@rules;
}

our %DEFAULT_REPORT_PARAM = (
	"ALERT_INACTIVITY_TIMESPAN"   => 30,
	"SESSION_RENAMING_TIMESPAN"   => 8640,
	"RENAMED_SESSION_RETENTION_TIMESPAN" => 1440,
	"RESOLVED_SESSION_RETENTION_TIMESPAN" => 43200,
	"EVENT_HISTORY_RETENTION_DAYS" => 28,
);

sub get_report_param ($$) {
	my ($reportrules, $alertgroup) = @_;
	my %param = %DEFAULT_REPORT_PARAM;
	foreach my $entry ( @$reportrules ){
		my $regexp = $$entry{alertgroup_regexp};
		next unless $alertgroup =~ $regexp;
		my $param = $$entry{param};
		die "SESSION_CLOSING_TIMESPAN is no longer supported; use ALERT_INACTIVITY_TIMESPAN, stopped"
			if exists $$param{SESSION_CLOSING_TIMESPAN};
		%param = (%param, %$param);
	}
	foreach my $name ( qw(ALERT_INACTIVITY_TIMESPAN SESSION_RENAMING_TIMESPAN
		RENAMED_SESSION_RETENTION_TIMESPAN RESOLVED_SESSION_RETENTION_TIMESPAN) ){
		die "$name for '$alertgroup' must be a positive integer, stopped"
			unless $param{$name} =~ m"\A\d+\z" && $param{$name} > 0;
	}
	return \%param;
}

#### I/O functions
sub lock_following_steps ($) {
	my ($lockname) = @_;
	my $f = "$main::WORKDIR/aq2_lock.$lockname";
	open my $h, ">>", $f or die "$f: cannot open, stopped";
	flock $h, (LOCK_EX | LOCK_NB) or exit 0;
	return $h;
}

sub unlock_previous_steps ($) {
	my ($h) = @_;
	close $h;
}

sub read_alertid ($);

sub run_periodic_subcmd_if_due ($$$) {
	my ($name, $minimum_elapsed_seconds, $action) = @_;
	die "invalid subcmd name, stopped"
		unless $name =~ m"\A[-\w]+\z";
	die "invalid subcmd interval, stopped"
		unless $minimum_elapsed_seconds > 0;
	die "invalid subcmd action, stopped"
		unless ref($action) eq "CODE";

	my $path = "$main::WORKDIR/aq2_timestamp_of_last_subcmd_$name";
	if( -e $path ){
		my @stat = stat $path;
		die "$path: cannot read timestamp, stopped" unless @stat;
		return if time - $stat[9] < $minimum_elapsed_seconds;
	}

	$action->();

	open my $h, '>', $path or die "$path: cannot open, stopped";
	close $h or die "$path: cannot close, stopped";
}

sub session_info_path () {
	return "$main::WORKDIR/aq2_session_info.ndjson";
}

sub validate_session_info_record ($) {
	my ($record) = @_;
	my $path = session_info_path;
	die "$path: invalid or legacy session info record, stopped"
		unless ref($record) eq "HASH"
			&& defined $$record{uuid}
			&& defined $$record{alertgroup}
			&& defined $$record{lifecycle}
			&& defined $$record{creation_unixtime}
			&& defined $$record{alert_started_unixtime}
			&& $$record{creation_unixtime} =~ m"\A\d+\z"
			&& $$record{alert_started_unixtime} =~ m"\A\d+\z";
	NCRTReportCommon::validate_uuid $$record{uuid};
	NCRTReportCommon::validate_alertgroup $$record{alertgroup};
	my $lifecycle = $$record{lifecycle};
	if( $lifecycle eq "renamed" ){
		die "$path: invalid or legacy renamed session, stopped"
			unless defined $$record{renamed_unixtime}
				&& $$record{renamed_unixtime} =~ m"\A\d+\z"
				&& defined $$record{next_uuid};
		NCRTReportCommon::validate_uuid $$record{next_uuid};
	}elsif( $lifecycle eq "resolved" ){
		die "$path: invalid or legacy resolved session, stopped"
			unless defined $$record{alert_resolved_unixtime}
				&& $$record{alert_resolved_unixtime} =~ m"\A\d+\z";
	}elsif( $lifecycle ne "active" ){
		die "$path: invalid or legacy session lifecycle, stopped";
	}
}

sub read_session_info_records () {
	my $path = session_info_path;
	return {} unless -e $path;
	open my $h, '<', $path or die "$path: cannot open, stopped";
	my %records_by_uuid;
	while( my $line = <$h> ){
		chomp $line;
		next if $line eq "";
		my $record = $JSON->decode($line);
		validate_session_info_record $record;
		$records_by_uuid{$$record{uuid}} = $record;
	}
	close $h or die "$path: cannot close, stopped";
	return \%records_by_uuid;
}

sub read_session_info ($) {
	my ($uuid) = @_;
	my $path = session_info_path;
	return unless -e $path;
	open my $h, '<', $path or die "$path: cannot open, stopped";
	my $matched_record;
	while( my $line = <$h> ){
		next if $line =~ m"\A\s*\z";
		my $record = $JSON->decode($line);
		validate_session_info_record $record;
		$matched_record = $record if $$record{uuid} eq $uuid;
	}
	close $h or die "$path: cannot close, stopped";
	return $matched_record;
}

sub append_session_info_record ($) {
	my ($record) = @_;
	my $path = session_info_path;
	open my $h, '>>', $path or die "$path: cannot open, stopped";
	print $h $JSON->encode($record), "\n"
		or die "$path: cannot write, stopped";
	close $h or die "$path: cannot close, stopped";
}

sub write_session_info_records ($) {
	my ($records_by_uuid) = @_;
	my $path = session_info_path;
	my $temporary_path = "$path.tmp.$$";
	open my $h, '>', $temporary_path
		or die "$temporary_path: cannot open, stopped";
	foreach my $uuid ( sort keys %$records_by_uuid ){
		print $h $JSON->encode($$records_by_uuid{$uuid}), "\n"
			or die "$temporary_path: cannot write, stopped";
	}
	close $h or die "$temporary_path: cannot close, stopped";
	rename $temporary_path, $path
		or die "$temporary_path: cannot rename to $path, stopped";
}

sub make_session_info_record ($$$$) {
	my ($uuid, $alertgroup, $creation_unixtime, $alert_started_unixtime) = @_;
	return {
		"uuid" => $uuid,
		"alertgroup" => $alertgroup,
		"lifecycle" => "active",
		"creation_unixtime" => $creation_unixtime,
		"alert_started_unixtime" => $alert_started_unixtime,
	};
}

sub list_session_uuids () {
	my $records_by_uuid = read_session_info_records;
	return sort keys %$records_by_uuid;
}

sub initialize_workdirs () {
	mkdir_or_die "$main::WORKDIR/aq2_event_history";
	mkdir_or_die "$main::WORKDIR/aq2_session_state";
	my $path = session_info_path;
	open my $h, '>>', $path or die "$path: cannot open, stopped";
	close $h or die "$path: cannot close, stopped";
}

sub list_alertgroups_with_history () {
	my @r;
	my $f = "$main::WORKDIR/aq2_event_history";
	return () unless -d $f;
	opendir my $h, $f or die "$f: cannot open, stopped";
	while( my $e = readdir $h ){
		next unless eval { validate_alertgroup $e; 1 };
		next unless -d "$f/$e";
		push @r, $e;
	}
	close $h;
	return @r;
}

sub remove_event_history_for_alertgroup ($) {
	my ($alertgroup) = @_;
	my $d = "$main::WORKDIR/aq2_event_history/$alertgroup";
	rmdir_or_die $d;
}

sub daily_history_path ($$$) {
	my ($root, $alertgroup, $unixtime) = @_;
	validate_alertgroup $alertgroup;
	my $timestamp = mktimestamp $unixtime;
	my $date = substr $timestamp, 0, 10;
	return "$root/$alertgroup/$date.ndjson";
}

sub append_history_record ($$$) {
	my ($root, $alertgroup, $record) = @_;
	my $path = daily_history_path $root, $alertgroup, $$record{unixtime};
	my $dir = "$root/$alertgroup";
	mkdir_or_die $dir;
	open my $h, '>>', $path or die "$path: cannot open, stopped";
	my $json = $JSON->encode($record);
	print $h $json, "\n" or die "$path: cannot append, stopped";
	close $h or die "$path: cannot close, stopped";
}

sub read_daily_history_file ($) {
	my ($path) = @_;
	open my $h, '<', $path or die "$path: cannot open, stopped";
	my @records;
	my $line_number = 0;
	while( my $line = <$h> ){
		$line_number++;
		chomp $line;
		die "$path:$line_number: empty history line, stopped" if $line eq "";
		my $record = eval { $JSON->decode($line); };
		die "$path:$line_number: invalid JSON history record, stopped" if $@ || ref($record) ne "HASH";
		die "$path:$line_number: invalid history timestamp, stopped"
			unless defined $$record{unixtime} && $$record{unixtime} =~ m"\A\d+(?:\.\d+)?\z";
		push @records, {
			"record" => $record,
			"raw" => $line,
			"line_number" => $line_number,
		};
	}
	close $h or die "$path: cannot close, stopped";
	return @records;
}

sub list_daily_history_files ($) {
	my ($dir) = @_;
	return () unless -d $dir;
	opendir my $h, $dir or die "$dir: cannot open, stopped";
	my @files = sort grep { m"\A\d{4}-\d{2}-\d{2}\.ndjson\z" } readdir $h;
	close $h;
	return map { "$dir/$_" } @files;
}

sub list_event_snapshots ($;$$) {
	my ($alertgroup, $start_unixtime, $end_unixtime) = @_;
	validate_alertgroup $alertgroup;
	my $basedir = "$main::WORKDIR/aq2_event_history";
	my $dir = "$basedir/$alertgroup";
	my $start_date = defined $start_unixtime
		? substr mktimestamp($start_unixtime), 0, 10 : substr mktimestamp(0),    0, 10;
	my $end_date = defined $end_unixtime
		? substr mktimestamp($end_unixtime),   0, 10 : substr mktimestamp(time), 0, 10;
	my @records;
	foreach my $path ( list_daily_history_files $dir ){
		my ($date) = $path =~ m"/(\d{4}-\d{2}-\d{2})\.ndjson\z";
		next if $date lt $start_date;
		next if $date gt $end_date;
		foreach my $item ( read_daily_history_file $path ){
			my $record = $$item{record};
			next if defined $start_unixtime && $$record{unixtime} < $start_unixtime;
			next if defined $end_unixtime   && $$record{unixtime} > $end_unixtime;
			push @records, {
				%$record,
				"_line_number" => $$item{line_number},
			};
		}
	}
	return @records;
}

sub list_sorted_event_snapshots ($;$$) {
	my ($alertgroup, $start_unixtime, $end_unixtime) = @_;
	return sort {
		$$a{unixtime} <=> $$b{unixtime}
			|| $$a{_line_number} <=> $$b{_line_number}
	} list_event_snapshots $alertgroup, $start_unixtime, $end_unixtime;
}

sub event_snapshot_has_events ($) {
	my ($event_snapshot) = @_;
	foreach my $events ( values %$event_snapshot ){
		return 1 if ref($events) eq "ARRAY" && @$events;
	}
	return;
}

sub write_event_snapshot ($$$) {
	my ($alertgroup, $unixtime, $event_snapshot) = @_;
	my $dir = "$main::WORKDIR/aq2_event_history/$alertgroup";
	return unless -d $dir || event_snapshot_has_events $event_snapshot;
	append_history_record "$main::WORKDIR/aq2_event_history", $alertgroup, {
		"timestamp" => mktimestamp($unixtime),
		"unixtime" => $unixtime,
		"events" => $event_snapshot,
	};
}

sub read_latest_event_snapshot ($;$) {
	my ($alertgroup, $at_unixtime) = @_;
	$at_unixtime //= time;
	my $dir = "$main::WORKDIR/aq2_event_history/$alertgroup";
	my $end_date = substr mktimestamp($at_unixtime), 0, 10;
	my @paths = reverse list_daily_history_files $dir;
	foreach my $path ( @paths ){
		my ($date) = $path =~ m"/(\d{4}-\d{2}-\d{2})\.ndjson\z";
		next if $date gt $end_date;
		my @records = read_daily_history_file $path;
		my @eligible = sort {
			$$b{record}->{unixtime} <=> $$a{record}->{unixtime}
				|| $$b{line_number} <=> $$a{line_number}
		}
			grep { $$_{record}->{unixtime} <= $at_unixtime } @records;
		next unless @eligible;
		my $latest = $eligible[0]->{record};
		return $$latest{events}, $$latest{unixtime}, $$latest{timestamp};
	}
	return;
}

sub prune_daily_history ($$$) {
	my ($root, $alertgroup, $cutoff) = @_;
	my $dir = "$root/$alertgroup";
	return unless -d $dir;
	my $cutoff_date = substr mktimestamp($cutoff), 0, 10;
	foreach my $path ( list_daily_history_files $dir ){
		my $date = substr $path, length($dir) + 1, 10;
		if( $date lt $cutoff_date ){
			unlink $path or die "$path: cannot remove, stopped";
		}
	}
}

sub prune_event_history ($) {
	my ($reportrules) = @_;
	my $root = "$main::WORKDIR/aq2_event_history";
	return unless -d $root;
	opendir my $h, $root or die "$root: cannot open, stopped";
	my @alertgroups;
	while( my $name = readdir $h ){
		next if $name =~ m"\A(?:\.|\.\.)\z";
		next unless -d "$root/$name";
		push @alertgroups, $name;
	}
	close $h;
	foreach my $alertgroup ( @alertgroups ){
		validate_alertgroup $alertgroup;
		my $param = get_report_param $reportrules, $alertgroup;
		my $retention_days = $$param{EVENT_HISTORY_RETENTION_DAYS};
		die "EVENT_HISTORY_RETENTION_DAYS for '$alertgroup' must be a positive integer, stopped"
			unless $retention_days =~ m"\A\d+\z" && $retention_days > 0;
		my $cutoff = time - $retention_days * 24 * 60 * 60;
		prune_daily_history $root, $alertgroup, $cutoff;
	}
}

####

sub read_alertid ($) {
	my ($alertgroup) = @_;
	my $f = "$main::WORKDIR/aq2_session_state/$alertgroup.json";
	return unless -f $f;
	open my $h, "<", $f or die "$f: cannot open, stopped";
	my $json = join "", <$h>;
	close $h;
	my $obj = eval { $JSON->decode( $json ); };
	return $$obj{uuid}, $$obj{creation_unixtime};
}

sub write_alertid ($$$) {
	my ($alertgroup, $uuid, $creation_unixtime) = @_;
	validate_alertgroup $alertgroup;
	my $f = "$main::WORKDIR/aq2_session_state/$alertgroup.json";
	open my $h, ">", $f or die "$f: cannot open, stopped";
	print $h $JSON->encode( {
		"uuid"      => $uuid,
		"creation_unixtime"  => $creation_unixtime,
		"creation_timestamp" => mktimestamp($creation_unixtime),
	} );
	close $h;
}

sub remove_alertid ($) {
	my ($alertgroup) = @_;
	my $f = "$main::WORKDIR/aq2_session_state/$alertgroup.json";
	return 1 unless -f $f;
	return unlink $f;
}

####

####

sub sort_by_rules (\%$) {
	my ($var, $rules) = @_;
	my @r;
	foreach my $rule ( @$rules ){
		my $alertgroup = $$rule{alertgroup};
		my $conditions = $$rule{conditions};
		my $hit = 1;
		my %captured;
		foreach my $condition ( @$conditions ){
			my $op     = $$condition{op};
			my $name   = $$condition{name};
			my $regexp = $$condition{regexp};
			my $value = $$var{$name};
			if( ref($value) eq 'ARRAY' ){
				if    ( $op eq "match" ){
					my $h;
					foreach my $v ( @$value ){
						next unless $v =~ $regexp;
						$h = 1;
						while( my ($k, $v) = each %+ ){
							$captured{$k} = $v;
						}
						last;
					}
					unless( $h ){
						$hit = undef;
						last;
					}
				
				}elsif( $op eq "unmatch" ){
					my $h;
					foreach my $v ( @$value ){
						next unless $v =~ $regexp;
						$h = 1;
						last;
					}
					if( $h ){
						$hit = undef;
						last;
					}
				}
			}else{
				if    ( $op eq "match" ){
					unless( $value =~ $regexp ){
						$hit = undef;
						last;
					}
					while( my ($k, $v) = each %+ ){
						$captured{$k} = $v;
					}
				}elsif( $op eq "unmatch" ){
					unless( $value !~ $regexp ){
						$hit = undef;
						last;
					}
				}
			}
		}
		next unless $hit;

		my $expaneded_alertgroup = expand_named_placeholders $alertgroup, \%captured, $var;
		push @r, $expaneded_alertgroup;
	}		
	return @r;
}

sub open_livestatus_socket ($$) {
	my ($req, $columns) = @_;

	socket my $h, PF_UNIX, SOCK_STREAM, 0 or die;
	connect $h, sockaddr_un($LIVESTATUS_SOCKET) or die;
	$h->autoflush(1);
	print $h "$req\n";
	print $h "Columns: $columns\n";
	print $h "\n";
	shutdown $h, 1;
	return $h;
}

our @text_of_state = (
	'OK',
	'Warning',
	'Critical',
	'Unknown',
);

sub load_and_group_host_events_by_alertgroup ($$$) {
	my ($snapshots_by_alertgroup, $sortrules_of_host, $sortrules_of_perf) = @_;

	my $h = open_livestatus_socket
		"GET hosts", 
		"host_groups host_name custom_variables state state_type last_hard_state perf_data";

	while( my $i = <$h> ){
       		$_ = decode_utf8( $i );
		chomp;
		unless( m"^([^;]*);([^;]+);([^;]*);(\d*);(\d*);(\d*);(.*)$" ){
			die "$_: invalid livestatus date, stopped";
		}

		my $host_groups      = $1;
		my $host	     = $2;
		my $custom_variables = $3;
		my $state            = $4;
		my $state_type       = $5;
		my $last_hard_state  = $6;
		my $perf_data        = $7;

		my $hard_state = $state_type == 1 ? $state : $last_hard_state;
		
		#
		my @host_groups;
		@host_groups = split m",+", $host_groups unless $host_groups eq '';

		#
		my %custom_variables;
		if( $custom_variables ne '' ){
			foreach my $kv ( split m",", $custom_variables ){
				$kv =~ m"^(\w+)\|(.*)$" or die;
				$custom_variables{$1} = $2;
			}
		}

		if( $hard_state ){
			my $text_of_state = $text_of_state[$hard_state];
			my %var = (
				%custom_variables,
				"host_groups" => \@host_groups,
				"host"    => $host,
				"state"   => $text_of_state,
			);
			my @sorted = sort_by_rules %var, $sortrules_of_host;
			@sorted = ("__Dropped__") unless @sorted;
			foreach my $aq2 ( @sorted ){
				push @{ $$snapshots_by_alertgroup{$aq2}->{host_events} }, \%var;
			}
		}
		
		foreach my $p ( split m"\s+", $perf_data ){
			die "$p, stopped" unless $p =~ m"^
				([^=]+)=(-?\d[^;]*)(?:s|ms|us|%|B|KB|MB|GB|TB|c)?
				;(?:([^;:]*)(?::([^;:]*))?)
				;(?:([^;:]*)(?::([^;:]*))?)
			"x;
			my $k = $1;
			my $v = $2;
			my $warn_min = $3;
			my $warn_max = $4;
			my $warn = $3 ne '' ? "[$3,$4]" : undef;
			my $crit_min = $5;
			my $crit_max = $6;
			my $crit = $6 ne '' ? "[$5,$6]" : undef;
			my $perf_state = 0;
			my $perf_statetext;
			if    ( $crit_min ne '' && $v < $crit_min ){
				$perf_state = 2; $perf_statetext = 'under_crit';
			}elsif( $crit_max ne '' && $v > $crit_max ){
				$perf_state = 2; $perf_statetext = 'over_crit';
			}elsif( $warn_min ne '' && $v < $warn_min ){
				$perf_state = 1; $perf_statetext = 'under_warn';
			}elsif( $warn_max ne '' && $v > $warn_max ){
				$perf_state = 1; $perf_statetext = 'over_warn';
			}

			if( $perf_state ){
				my $text_of_state = $text_of_state[$perf_state];
				my %var = (
					%custom_variables,
					"host_groups" => \@host_groups,
					"host"      => $host,
					"state"     => $text_of_state,
					"perf"      => $k,
					"value"     => $v,
					"perfstate" => $perf_statetext,
					"warn_min"  => $warn_min,
					"warn_max"  => $warn_max,
					"warn"      => $warn,
					"crit_min"  => $crit_min,
					"crit_max"  => $crit_max,
					"crit"      => $crit,
				);
				my @sorted = sort_by_rules %var, $sortrules_of_perf;
				@sorted = ("__Dropped__") unless @sorted;
				foreach my $aq2 ( @sorted ){
					push @{ $$snapshots_by_alertgroup{$aq2}->{perf_events} }, \%var;
				}
			}
		}
	}
	close $h;
}

sub load_and_group_service_events_by_alertgroup ($$$) {
	my ($snapshots_by_alertgroup, $sortrules_of_service, $sortrules_of_perf) = @_;

	my $h = open_livestatus_socket
		"GET services", 
		"service_groups host_name description custom_variables state state_type last_hard_state perf_data";

	while( my $i = <$h> ){
       		$_ = decode_utf8( $i );
		chomp;
		unless( m"^([^;]*);([^;]+);([^;]+);([^;]*);(\d*);(\d*);(\d*);(.*)$" ){
			die "$_: invalid livestatus date, stopped";
		}

		my $service_groups   = $1;
		my $host	     = $2;
		my $service          = $3;
		my $custom_variables = $4;
		my $state            = $5;
		my $state_type       = $6;
		my $last_hard_state  = $7;
		my $perf_data        = $8;

		my $hard_state = $state_type == 1 ? $state : $last_hard_state;
		next if $service_groups eq '';
		
		#
		my @service_groups;
		@service_groups = split m",+", $service_groups unless $service_groups eq '';

		#
		my %custom_variables;
		if( $custom_variables ne '' ){
			foreach my $kv ( split m",", $custom_variables ){
				$kv =~ m"^(\w+)\|(.*)$" or die;
				$custom_variables{$1} = $2;
			}
		}

		if( $hard_state ){
			my $text_of_state = $text_of_state[$hard_state];
			my %var = (
				%custom_variables,
				"service_groups" => \@service_groups,
				"host"    => $host,
				"service" => $service,
				"state"   => $text_of_state,
			);
			my @sorted = sort_by_rules %var, $sortrules_of_service;
			@sorted = ("__Dropped__") unless @sorted;
			foreach my $aq2 ( @sorted ){
				push @{ $$snapshots_by_alertgroup{$aq2}->{service_events} }, \%var;
			}
		}
		
		foreach my $p ( split m"\s+", $perf_data ){
			die "$p, stopped" unless $p =~ m"^
				([^=]+)=(-?\d[^;]*)(?:s|ms|us|%|B|KB|MB|GB|TB|c)?
				;(?:([^;:]*)(?::([^;:]*))?)
				;(?:([^;:]*)(?::([^;:]*))?)
			"x;
			my $k = $1;
			my $v = $2;
			my $warn_min = $3;
			my $warn_max = $4;
			my $warn = $3 ne '' ? "[$3,$4]" : undef;
			my $crit_min = $5;
			my $crit_max = $6;
			my $crit = $6 ne '' ? "[$5,$6]" : undef;
			my $perf_state = 0;
			my $perf_statetext;
			if    ( $crit_min ne '' && $v < $crit_min ){
				$perf_state = 2; $perf_statetext = 'under_crit';
			}elsif( $crit_max ne '' && $v > $crit_max ){
				$perf_state = 2; $perf_statetext = 'over_crit';
			}elsif( $warn_min ne '' && $v < $warn_min ){
				$perf_state = 1; $perf_statetext = 'under_warn';
			}elsif( $warn_max ne '' && $v > $warn_max ){
				$perf_state = 1; $perf_statetext = 'over_warn';
			}

			if( $perf_state ){
				my $text_of_state = $text_of_state[$perf_state];
				my %var = (
					%custom_variables,
					"service_groups" => \@service_groups,
					"host"    => $host,
					"service" => $service,
					"state"   => $text_of_state,
					"perf"      => $k,
					"value"     => $v,
					"perfstate" => $perf_statetext,
					"warn_min"  => $warn_min,
					"warn_max"  => $warn_max,
					"warn"      => $warn,
					"crit_min"  => $crit_min,
					"crit_max"  => $crit_max,
					"crit"      => $crit,
				);
				my @sorted = sort_by_rules %var, $sortrules_of_perf;
				@sorted = ("__Dropped__") unless @sorted;
				foreach my $aq2 ( @sorted ){
					push @{ $$snapshots_by_alertgroup{$aq2}->{perf_events} }, \%var;
				}
			}
		}
	}
	close $h;
}

sub load_and_group_events_by_alertgroup ($$$$) {
	my ($alertgroups, $sortrules_of_host, $sortrules_of_service, $sortrules_of_perf) = @_;
	my $snapshots_by_alertgroup = {};
	foreach my $alertgroup ( @$alertgroups, "__Dropped__", "__NaemonLiveStatus__" ){
		$$snapshots_by_alertgroup{$alertgroup} //= {
			host_events    => [],
			service_events => [],
			perf_events    => [],
		};
	}

	eval {
		load_and_group_host_events_by_alertgroup $snapshots_by_alertgroup, $sortrules_of_host, $sortrules_of_perf;
		load_and_group_service_events_by_alertgroup $snapshots_by_alertgroup, $sortrules_of_service, $sortrules_of_perf;
	};
	if( $@ ){
		push @{ $$snapshots_by_alertgroup{__NaemonLiveStatus__}->{host_events} }, {
			"host_groups" => [],
			"host" => "__localhost__",
			"state" => "Critical",
			"message" => $@,
		};
	}
	return $snapshots_by_alertgroup;
}

sub write_event_snapshots ($$) {
	my ($snapshots_by_alertgroup, $unixtime) = @_;
	while( my ($alertgroup, $event_snapshot) = each %$snapshots_by_alertgroup ){
		write_event_snapshot $alertgroup, $unixtime, $event_snapshot;
	}
}

####

1;


