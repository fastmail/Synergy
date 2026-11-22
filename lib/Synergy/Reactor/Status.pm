use v5.36.0;
package Synergy::Reactor::Status;

use Moose;
use DateTime;
with 'Synergy::Role::Reactor::CommandPost',
     'Synergy::Role::ProvidesUserStatus';

use utf8;
use namespace::clean;

use Future::AsyncAwait;
use List::Util qw(first);
use Synergy::CommandPost;
use Synergy::Util qw(parse_time_hunk day_name_from_abbr);
use Time::Duration::Parse;
use Time::Duration;

has monitored_channel_name => (
  is  => 'ro',
  isa => 'Str',
  predicate => 'has_monitored_channel',
);

has _last_chatter => (
  is      => 'ro',
  isa     => 'HashRef',
  default => sub {  {}  },
  traits  => [ 'Hash' ],
  handles => {
    record_last_chatter_for => 'set',
    last_chatter_for        => 'get',
  },
);

listener chatter => async sub ($self, $event) {
  return unless $event->is_public;
  return unless $self->has_monitored_channel;
  return unless $self->monitored_channel_name eq $event->from_channel->name;
  return unless $event->from_user;

  my $username = $event->from_user->username;
  $self->record_last_chatter_for($username, {
    when => $event->time,
    uri  => scalar $event->event_uri,
  });

  $self->save_state;

  return;
};

sub _remap_to_user_ids ($self, $hashref) {
  my $ud = $self->hub->user_directory;
  my %id_keyed;
  for my $username (keys %$hashref) {
    my $user = $ud->user_named($username) or next;
    $id_keyed{ $user->id } = $hashref->{$username};
  }
  return \%id_keyed;
}

sub _remap_from_user_ids ($self, $hashref) {
  my $ud = $self->hub->user_directory;
  my %username_keyed;
  for my $user_id (keys %$hashref) {
    my $user = $ud->user_by_id($user_id) or next;
    $username_keyed{ $user->username } = $hashref->{$user_id};
  }
  return \%username_keyed;
}

sub state ($self) {
  return {
    chatter => $self->_remap_to_user_ids($self->_last_chatter),
    doings  => $self->_remap_to_user_ids($self->_user_doings),
  };
}

after register_with_hub => sub ($self, @) {
  if (my $state = $self->fetch_state) {
    if ($state->{chatter}) {
      $self->_last_chatter->%* = $self->_remap_from_user_ids($state->{chatter})->%*;
    }

    if ($state->{doings}) {
      my $doings = $self->_user_doings;
      %$doings = $self->_remap_from_user_ids($state->{doings})->%*;
    }
  }
};

sub user_status_for ($self, $event, $user) {
  return (
    $self->_doing_status($event, $user),
    $self->_business_hours_status($event, $user),
    $self->_chatter_status($event, $user),
  );
}

sub _doing_status ($self, $event, $user) {
  return unless my @doings = $self->doings_for_user($user);

  @doings = (
    (grep {; ! $_->{until} } @doings),
    (sort {; $a->{until} <=> $b->{until} } grep {; $_->{until} } @doings),
  );

  # If you've let it sit that long, it's probably bunk now. -- rjbs, 2020-12-23
  @doings = grep {; time - $_->{since} < 5 * 86_400 } @doings;

  my $from_user = $event->from_user;
  my $reply = q{};

  for my $doing (@doings) {
    my $ago = time - $doing->{since};
    $ago -= $ago % 60;

    $reply .= sprintf "Since %s, %sdoing: %s\n",
      ago($ago),
      ($doing->{until}
        ? ("until " . $from_user->format_timestamp($doing->{until}) . ", ")
        : q{}),
      $doing->{desc} . ($doing->{dnd} ? ' (dnd)' : '');
  }

  chomp $reply;
  return $reply;
}

sub _business_hours_status ($self, $event, $user) {
  my $hours = $self->hub->user_directory->get_user_preference(
    $user,
    'business-hours',
  );

  return unless $hours;

  my $target_tz = $user->time_zone;
  my $now       = DateTime->now(time_zone => $target_tz);
  my $dow = [ qw(sun mon tue wed thu fri sat) ]->[ $now->day_of_week % 7 ];
  my $today_hrs = $hours->{$dow};

  unless ($today_hrs) {
    return sprintf "%s %sn't work on %ss.",
      $user->they,
      $user->they eq 'they' ? 'do' : 'does',
      $now->day_name;
  }

  my $shift = $user->shift_for_day($self->hub, $now);

  my $time  = $now->format_cldr('HH:mm');

  if ($time lt $today_hrs->{start} or $time gt $today_hrs->{end}) {
    if (! $shift) {
      return sprintf "It's outside of %s normal business hours, *and* %s off today.",
        $user->their, $user->theyre;
    }

    return sprintf "It's outside of %s normal business hours.",
      $user->their;
  }

  unless ($shift) {
    return sprintf "%s off today.  Otherwise, it would be inside %s normal business hours.",
      ucfirst $user->theyre, $user->their;
  }

  my $trailer = '';
  if ($user->is_wfh_on($dow)) {
    $trailer = sprintf q{, and usually %s work%s from home on %ss},
      $user->they,
      $user->they eq 'they' ? '' : 's',   # sigh, english
      day_name_from_abbr($dow);
  }

  return sprintf "It's currently %s normal business hours%s.",
    $user->their,
    $trailer,
}

sub _chatter_status ($self, $event, $user) {
  if (my $last = $self->last_chatter_for($user->username)) {
    my $uri  = $last->{uri};
    my $when = $event->from_user->format_timestamp($last->{when});

    my $link_str = "chatter from " . $user->username;

    return {
      plain => sprintf("I last saw %s at %s%s",
        $link_str, $when, ($uri ? ": $uri" : q{.})),

      slack => sprintf("I last saw %s at %s.",
        ($uri ? "<$uri|$link_str>" : $link_str), $when),
    }
  }

  return sprintf "I've never seen any chatter from %s.", $user->username;
}

command status => {
  help => "*status for* `USER`: see what the user has been up to",
} => async sub ($self, $event, $rest) {
  unless (length $rest && $rest =~ /^(?:for\s+)?@?(\w+)\s*$/i) {
    return await $event->error_reply("It's:  *status for* `USER`");
  }

  my $who_name = $1;

  my $who = $self->resolve_name($who_name, $event->from_user);

  unless ($who) {
    return await $event->error_reply(qq{Sorry, I don't know who "$who_name" is.});
  }

  my $plain = q{};
  my $slack = q{};

  for my $comp ($self->hub->channels, $self->hub->reactors) {
    next unless $comp->does('Synergy::Role::ProvidesUserStatus');

    my (@statuses) = $comp->user_status_for($event, $who);

    for my $status (grep { defined } @statuses) {
      if (ref $status) {
        $plain .= "$status->{plain}\n";
        $slack .= "$status->{slack}\n";
      } else {
        $plain .= "$status\n";
        $slack .= "$status\n";
      }
    }
  }

  chomp $plain;
  chomp $slack;

  for ($plain, $slack) {
    $_ ||= sprintf "I don't have any information about %s at all!",
      $who->username;
  }

  return await $event->reply(
    $plain,
    {
      slack => $slack,
    }
  );
};

has _user_doings => (
  is  => 'ro',
  isa => 'HashRef',
  default => sub {  {}  },
);

sub doings_for_user ($self, $user) {
  return unless my $doings = $self->_user_doings->{ $user->username };

  my $now = time;

  # That's right, we'll modify the guts in place while reading them.  I don't
  # even regret this a little.  Yet.  -- rjbs, 2018-07-13
  @$doings = grep {; ! $_->{until} || $_->{until} > $now } @$doings;

  return @$doings;
}

command doing => {
  help_subcommand => 0,
  help  => <<'END'
*doing* `SOMETHING`: set what you're doing; something can end with some options, like…
• /for DURATION - only keep this status for a while
• /until TIME - like /for, but takes a time, not a duration
• /dnd - while this status is in effect, suppress nagging

*doing nothing*: clear any doings you had in place
END
} => async sub ($self, $event, $text) {
  unless (length $text) {
    return await $event->reply_error("Yeah, but doing what?");
  }

  my ($desc, $switches) = split m{/}, $text, 2;

  if ($desc eq 'nothing' && ! $switches) {
    delete $self->_user_doings->{ $event->from_user->username };
    return await $event->reply("Okay, back to business as usual.");
  }

  my %doing = (since => time, desc => $desc);

  if ($switches) {
    SWITCH: for my $switch (split m{\s+/}, $switches) {
      my ($name, $value) = split /\s+/, $switch, 2;

      if ($name eq 'dnd' or $name eq 'chill') {
        return await $event->error_reply("/$name doesn't take an argument")
          if length $value;

        $doing{dnd} = 1;
        next SWITCH;
      }

      if ($name eq 'u' or $name eq 'until') {
        my $until = parse_time_hunk("until $value", $event->from_user);

        return await $event->error_reply("I didn't understand your /until switch.")
          unless $until;

        return await $event->error_reply("Your /until switch seems to be in the past.")
          unless $until > time;

        $doing{until} = $until;
        next SWITCH;
      }

      if ($name eq 'f' or $name eq 'for') {
        my $until = parse_time_hunk("for $value", $event->from_user);

        return await $event->error_reply("I didn't understand your /for switch.")
          unless $until;

        return await $event->error_reply("Your /for switch seems to go into the past.")
          unless $until > time;

        $doing{until} = $until;
        next SWITCH;
      }

      return await $event->error_reply(qq{I don't understand the "/$name" switch.});
    }
  }

  my $doings = $self->_user_doings->{ $event->from_user->username } //= [];

  if ($doing{until}) {
    push @$doings, \%doing;
  } else {
    @$doings = \%doing;
  }

  return await $event->reply("Thanks for letting me know what you're doing!");
};

1;
