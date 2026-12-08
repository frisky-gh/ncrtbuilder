package NCRTReportCommon;

use strict;
use Exporter 'import';
use OSSP::uuid;
use Time::Local qw(timelocal);

our @EXPORT = qw(
	mktimestamp
	parse_local_timestamp
	mkuuid
	validate_uuid
	validate_alertgroup
	safesprintf
	ltsv2var
	var2ltsv
	path_encode
	path_decode
	expand_named_placeholders
	openlog
	debuglog
	errorlog
	mkdir_or_die
	system_or_die
	rmdir_or_die
);

our $DEBUG = 0;
our $LOG_HANDLE;

sub mktimestamp (;$) {
	my $t = shift // time;
	my ($sec, $min, $hour, $day, $mon, $year) = localtime $t;
	return sprintf "%04d-%02d-%02d_%02d:%02d:%02d",
		$year + 1900, $mon + 1, $day, $hour, $min, $sec;
}

sub parse_local_timestamp ($) {
	my ($timestamp) = @_;
	$timestamp =~ m"\A(\d{4})-(\d{2})-(\d{2})_(\d{2}):(\d{2}):(\d{2})\z"
		or die "invalid local timestamp, stopped";
	my $unixtime = eval { timelocal $6, $5, $4, $3, $2 - 1, $1; };
	die "invalid local timestamp, stopped"
		if $@ || mktimestamp($unixtime) ne $timestamp;
	return $unixtime;
}

sub mkuuid () {
	my $uuid = new OSSP::uuid;
	$uuid->make("v4", undef, undef);
	return $uuid->export("str");
}

sub validate_uuid ($) {
	my ($uuid) = @_;
	die "invalid UUID, stopped"
		unless $uuid =~ m"\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z";
}

sub validate_alertgroup ($) {
	my ($alertgroup) = @_;
	die "invalid alertgroup, stopped"
		unless $alertgroup =~ m"\A[-\w][-.\w]*\z";
}

sub safesprintf (@) {
	my ($format, @args) = @_;
	my $text = sprintf $format, @args;
	$text =~ s{([\x00-\x1f\x7f])}{"\\x" . unpack('H2', $1);}eg;
	return $text;
}

sub ltsv2var ($) {
	my ($ltsv) = @_;
	my %var;
	foreach my $kv ( split m"\t", $ltsv ){
		next unless $kv =~ m"\A([-.\w]+):(.*)\z";
		$var{$1} = $2;
	}
	return %var;
}

sub var2ltsv (\%) {
	my ($var) = @_;
	my @ltsv;
	push @ltsv, "timestamp:" . $var->{timestamp}
		if defined $var->{timestamp};
	foreach my $k ( sort { $a cmp $b } keys %$var ){
		next if $k eq 'timestamp';
		push @ltsv, "$k:" . $var->{$k};
	}
	return join "\t", @ltsv;
}

sub path_encode ($) {
	my ($text) = @_;
	$text =~ s{([\x00-\x1f/\x7f])}{"\%" . unpack('H2', $1);}eg;
	return $text;
}

sub path_decode ($) {
	my ($text) = @_;
	$text =~ s{%([0-9a-fA-F]{2})}{pack('H2', $1);}eg;
	return $text;
}

sub expand_named_placeholders ($%) {
	my ($text, @params_list) = @_;
	$text =~ s{<(\w+)>}{
		my $r;
		foreach( @params_list ){
			$r = $$_{$1};
			last if defined $r;
		}
		$r;
	}eg;
	return $text;
}

sub openlog (;$) {
	my ($relative_logfile) = @_;
	my $logfile = "$main::WORKDIR/" . ($relative_logfile // "ncrtreport.log");
	open $LOG_HANDLE, '>>', $logfile or return;
	my $old = select $LOG_HANDLE;
	$| = 1;
	select $old;
}

sub debuglog ($;@) {
	return unless $DEBUG;
	openlog unless defined $LOG_HANDLE;
	print $LOG_HANDLE mktimestamp(time), " ", safesprintf(@_), "\n";
}

sub errorlog ($;@) {
	openlog unless defined $LOG_HANDLE;
	print $LOG_HANDLE mktimestamp(time), " ", safesprintf(@_), "\n";
}

sub mkdir_or_die ($) {
	my ($directory) = @_;
	return if -d $directory;
	mkdir $directory or die "$directory: cannot create, stopped";
}

sub system_or_die ($) {
	my ($command) = @_;
	my $result = system $command;
	if( $result == -1 ){
		die "$command: failed to execute: $!, stopped";
	}elsif( $result & 127 ){
		die sprintf "%s: child died with signal %d, %s coredump, stopped",
			$command, ($result & 127), ($result & 128) ? 'with' : 'without';
	}elsif( ($result >> 8) != 0 ){
		die sprintf "%s: child exited with value %d, stopped",
			$command, $result >> 8;
	}
}

sub rmdir_or_die ($) {
	my ($directory) = @_;
	return unless -d $directory;
	opendir my $handle, $directory
		or die "$directory: cannot open, stopped";
	my @entries = readdir $handle;
	close $handle;
	foreach( @entries ){
		next if m"\A(?:\.|\.\.)\z";
		unlink "$directory/$_" or die "$directory/$_: cannot remove, stopped";
	}
	rmdir $directory or die "$directory: cannot remove, stopped";
}

1;
