#!perl
use v5.36.0;

use lib 't/lib';

use DateTime;
use DBI;
use File::Temp qw(tempdir);
use Test::More;

use Synergy::Logger::Test '$Logger';
use Synergy::Rototron;

package Local::UserDirectory {
  sub new ($class) { bless {}, $class }

  # With no user found, availability is decided by the database alone, not by
  # anybody's working hours.
  sub user_named { return undef }
}

sub checker_for ($db_path) {
  return Synergy::Rototron::AvailabilityChecker->new({
    db_path        => $db_path,
    calendars      => [],
    jmap_client    => undef,
    user_directory => Local::UserDirectory->new,
  });
}

sub dt ($ymd) {
  my ($y, $m, $d) = split /-/, $ymd;
  return DateTime->new(year => $y, month => $m, day => $d);
}

# Run setup SQL (if any) to make a preexisting database, then apply the given
# changes with one checker and check the results with another, so we know that
# they made it to disk.
sub availability_ok ($desc, $arg) {
  subtest $desc => sub {
    my $db_path = tempdir(CLEANUP => 1) . "/availability.sqlite";

    if ($arg->{existing_sql}) {
      my $dbh = DBI->connect("dbi:SQLite:$db_path", undef, undef, { RaiseError => 1 });
      $dbh->do($_) for $arg->{existing_sql}->@*;
      $dbh->disconnect;
    }

    my $writer = checker_for($db_path);
    $writer->set_user_unavailable_on($_->[0], dt($_->[1])) for $arg->{block}->@*;
    $writer->set_user_available_on($_->[0], dt($_->[1]))   for $arg->{unblock}->@*;
    $writer->update_manual_assignments($_)                 for $arg->{assign}->@*;

    my $reader = checker_for($db_path);

    for my $check ($arg->{expect_available}->@*) {
      my ($username, $ymd, $expect) = @$check;
      is(
        !!$reader->user_is_available_on($username, dt($ymd)),
        !!$expect,
        "$username is " . ($expect ? 'available' : 'unavailable') . " on $ymd",
      );
    }

    for my $check ($arg->{expect_assigned}->@*) {
      my ($rotor_name, $ymd, $expect) = @$check;
      my $rotor = Synergy::Rototron::Rotor->new({
        name        => $rotor_name,
        description => $rotor_name,
        staff       => undef,
        full_staff  => [],
        calendar_id => 'cal-1',
        availability_checker => $reader,
      });

      is(
        $reader->manual_assignment_for($rotor, dt($ymd)),
        $expect,
        "$rotor_name on $ymd is assigned to " . ($expect // '(nobody)'),
      );
    }
  };
}

availability_ok(
  'no database yet, and nothing to put in it',
  {
    expect_available => [ [ 'alice', '2026-12-23', 1 ] ],
    expect_assigned  => [ [ 'triage', '2026-12-23', undef ] ],
  },
);

availability_ok(
  'no database yet, then changes are made',
  {
    block => [
      [ 'alice', '2026-12-23' ],
      [ 'alice', '2026-12-23' ], # blocking twice is okay
      [ 'alice', '2026-12-24' ],
    ],
    unblock => [ [ 'alice', '2026-12-24' ] ],
    assign  => [
      { triage => { '2026-12-23' => 'alice', '2026-12-24' => 'alice' } },
      { triage => { '2026-12-23' => 'bob',   '2026-12-24' => undef   } },
    ],
    expect_available => [
      [ 'alice', '2026-12-23', 0 ],
      [ 'alice', '2026-12-24', 1 ],
      [ 'bob',   '2026-12-23', 1 ],
    ],
    expect_assigned => [
      [ 'triage', '2026-12-23', 'bob' ],
      [ 'triage', '2026-12-24', undef ],
    ],
  },
);

availability_ok(
  'an existing database keeps its contents',
  {
    existing_sql => [
      'CREATE TABLE blocked_days (username text not null, date text not null, reason text, unique(username, date))',
      'CREATE TABLE manual_assignments (rotor_name text not null, date text not null, username text not null, unique(rotor_name, date))',
      q{INSERT INTO blocked_days VALUES ('alice', '2026-12-23', 'skiing')},
      q{INSERT INTO manual_assignments VALUES ('triage', '2026-12-23', 'bob')},
    ],
    expect_available => [ [ 'alice',  '2026-12-23', 0 ] ],
    expect_assigned  => [ [ 'triage', '2026-12-23', 'bob' ] ],
  },
);

done_testing;
