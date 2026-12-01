use v5.36.0;
package Synergy::External::Slack;

use Moose;
use namespace::autoclean;
use utf8;

use Future::AsyncAwait;
use JSON::MaybeXS qw(decode_json encode_json);
use IO::Async::Timer::Periodic;
use List::Util ();
use Net::Async::HTTP;
use Net::Async::WebSocket::Client;
use Data::Dumper::Concise;
use Defined::KV;

use Synergy::Logger '$Logger';

with 'Synergy::Role::HubComponent';

has app_key => ( is => 'ro', required => 1 );

has api_key => ( is => 'ro', required => 1 );

has privileged_api_key => (
  is => 'ro',
  lazy => 1,
  default => sub { $_[0]->api_key },
);

has connected => (
  is => 'rw',
  isa => 'Bool',
  default => '0',
);

has users => (
  is => 'ro',
  isa => 'HashRef',
  writer => '_set_users',
  predicate => '_has_users',
);

has channels => (
  is => 'ro',
  isa => 'HashRef',
  writer => '_set_channels',
  predicate => '_has_channels',
);

has group_conversations => (
  is => 'ro',
  isa => 'HashRef',
  writer => '_set_group_conversations',
  predicate => '_has_group_conversations',
);

has _channels_by_name => (
  is              => 'ro',
  isa             => 'HashRef',
  traits          => [ 'Hash' ],
  lazy            => 1,
  handles         => {
    channel_named => 'get',
  },
  default         => sub ($self) {
    my %by_name;
    for my $k (keys $self->channels->%*) {
      $by_name{ $self->channels->{ $k }{name} } = $self->channels->{ $k };
    }

    return \%by_name;
  },
);

# Unlike the other caches, this one starts out empty and fills in as we go:
# dm_channel_for_address opens (and remembers) DM channels one at a time, as we
# need them.  There's also reload_dm_channels, to get them all at once, but we
# don't do that at startup, because we've never needed to. -- rjbs, 2026-08-19
has dm_channels => (
  is      => 'ro',
  isa     => 'HashRef',
  traits  => [ 'Hash' ],
  writer  => '_set_dm_channels',
  default => sub { {} },
  handles => {
    dm_channel_for      => 'get',
    is_known_dm_channel => 'exists',
  },
);

has client => (
  is       => 'ro',
  required => 1,
  lazy     => 1,
  default  => sub {
    my $client = Net::Async::WebSocket::Client->new;
  },
);

has own_name => (
  is => 'ro',
  isa => 'Str',
  writer => '_set_own_name',
);

has own_id => (
  is => 'ro',
  isa => 'Str',
  writer => '_set_own_id',
);

has _team_data => (
  is => 'ro',
  writer => '_set_team_data',
);

has pending_frames => (
  is => 'ro',
  isa => 'HashRef',
  lazy => 1,
  default => sub { {} },
);

has pending_timeouts => (
  is => 'ro',
  isa => 'HashRef',
  lazy => 1,
  default => sub { {} },
);

async sub connect ($self) {
  $self->connected(0);

  my $json;

  my $user_info_res = await $self->hub->http_client->GET(
      "https://slack.com/api/auth.test", content_type => 'application/x-www-form-urlencoded', headers => { Authorization => "Bearer " . $self->api_key}
    );
  $json = decode_json($user_info_res->content);
  die "Could not connect to Slack RTM: $json->{error}"
      unless $json->{ok};

  $Logger->log($user_info_res->content);

  my $our_name = $json->{user};
  $our_name = 'synergy' if $our_name eq 'synergee';

  $Logger->log("we have a name: $our_name");

  $self->_set_own_name($our_name);
  $self->_set_own_id($json->{user_id});
  $self->_set_team_data({team => $json->{team}, team_id => $json->{team_id}});

  $json = undef;

  until ($json) {
    my $res = await $self->hub->http_client->POST(
      "https://slack.com/api/apps.connections.open", '', content_type => 'application/x-www-form-urlencoded', headers => { Authorization => "Bearer " . $self->app_key}
    );

    if ($res->code == 429) {
      $Logger->log('received 429 while connecting to Slack; will try again in 120s');
      await $self->loop->delay_future(after => 120);
      next;
    }

    $json = decode_json($res->content);

    my $reqh = $res->request->header('Authorization');

    die "Could not connect to Slack RTM: $json->{error} // $reqh"
      unless $json->{ok};
  }

  # This is a dumb hack: when I converted synergy to a Slack app, I gave her
  # perms to add a user with the name "synergee" because I thought "synergy"
  # would conflict. So now "synergee ++ do a thing" works, which is not ideal,
  # since we use often that as a way of joking about making tasks we'd never
  # do. I *think* that reinstalling the app to our workspace would fix this,
  # but I'm not entirely sure and I don't want to make everyone open yet
  # another DM with synergy, so here we are. -- michael, 2019-06-03

  my $client = $self->client;

  unless (List::Util::any {; $_ == $client } $self->loop->notifiers) {
    # When we're re-connecting after a frame transmission timeout, we're
    # already on the loop.  Just don't add it again.
    $self->loop->add($client);
  }

  # Websocket PING and PONG frames are required as keepalives for the Slack
  # Socket API
  $client->{on_ping_frame} = sub($self, $bytes) {
      $self->send_pong_frame('pong');
    };
  $client->{on_close_frame} = sub ($self, $bytes) {
      $self->connected(0);
      $Logger->log("We received a Websocket CLOSE frame! Will try to reconnect");
    };

  $client->connect(
    url => $json->{url},
    service => 'https',
    on_connected => sub {
      $self->connected(1);

      $self->flush_queue;

      state $i = 1;

      # Send pings to slack so it knows we're still alive
      my $timer = IO::Async::Timer::Periodic->new(
        notifier_name => 'slack-ping',
        interval => 10,
        on_tick  => sub {
          $Logger->log("Sending ping");
          $self->client->send_ping_frame('ping');
        }
      );

      $timer->start;
      $self->loop->add($timer);
    },
  );

  return;
}

sub send_frame ($self, $frame) {
  state $i = 1;
  my $frame_id = $i++;
  $frame->{id} = $frame_id;

  $Logger->log(['send_frame: %s', Dumper $frame]);

  if ($self->connected) {
    $Logger->log('sent frame');
    $self->client->send_frame(masked => 1, buffer => encode_json($frame));
  } else {
    $Logger->log('queued frame');
    # Save it til after we've successfully reconnected
    $self->queue_frame($frame);
  }

  # here we set up a timeout to wait for an ACK or reply.
  # if the frame has an envelope_id it's an ACK frame itself
  # which will not get ACKed back.
  # the timeout will get canceled in handle_frame if we get the expected reply.
  unless ($frame->{envelope_id}) {

    my $f = $self->loop->new_future;
    $self->pending_frames->{$frame_id} = $f;


    my $timeout = $self->loop->timeout_future(after => 10);
    $timeout->on_fail(sub {
      $Logger->log("failed to get response from slack; trying to reconnect");

      # XXX Blocking here is crappy.  This is another place where we've pushed
      # the "where is it async" around under the carpet, but haven't fully ironed
      # out the lump yet. -- rjbs, 2023-10-10
      $self->client->close;
      $self->connect->get;

      # Also fail any pending futures for this frame.
      my $f = delete $self->pending_frames->{$frame_id};
      $f->fail("timed out on connection to slack")  if $f;
    });

    $self->pending_timeouts->{$frame_id} = $timeout;

    return $f;
  }
}

sub handle_frame ($self, $slack_event) {
  # These are the only way we'll ever hear about somebody who joined, or
  # changed their name, after we started up.  Without them, we'd go on calling
  # them "<unknown user U123ABC>" until the next restart. -- rjbs, 2026-08-19

  $Logger->log(['handle_frame: %s', $slack_event ]);

  my $type = $slack_event->{type} // '';
  my $envelope_id = $slack_event->{envelope_id};

  # acknowledge frame
  if ($envelope_id) {
    $self->send_frame({
      envelope_id => $envelope_id,
    });
  }

  if ($type eq 'team_join' or $type eq 'user_change') {
    $self->_update_user($slack_event->{user});
    return;
  }

  # If this is a reply we were waiting for, we're going to clear the
  # timeout for that
  return unless my $reply_to = $slack_event->{reply_to};

  # Cancel the timeout, then mark the future done with the decoded frame
  # object.
  my $timeout = delete $self->pending_timeouts->{$reply_to};
  $timeout->cancel if $timeout;

  my $f = delete $self->pending_frames->{$reply_to};
  return unless $f;

  $f->done({
    type => 'slack',
    transport_data => $slack_event,
  });
}

has _frame_queue => (
  is      => 'ro',
  isa     => 'ArrayRef',
  traits  => [ 'Array' ],
  lazy    => 1,
  handles => {
    _next_frame       => 'shift',
    queue_frame       => 'push',
    has_queued_frames => 'count',
  },
  default => sub { [] },
);

sub flush_queue ($self) {
  while ($self->has_queued_frames) {
    $self->client->send_frame(
      masked => 1,
      buffer => encode_json($self->_next_frame)
    );
  }
}

sub send_message ($self, $channel, $text, $alts = {}) {
  if (my $r = $alts->{slack_reaction}) {
    # For annoying reasons, and only for now (I hope), a slack_reaction
    # alternative must include the inciting event.  If it doesn't, we can't
    # find the message to which we react!  If we don't have the event, or if
    # the event isn't from Slack, we'll fall back. -- rjbs, 2018-06-13
    my $e = $r->{event};

    if ( $e
      && $e->from_channel->isa('Synergy::Channel::Slack')
      && $e->from_channel->slack == $self # O_O -- rjbs, 2018-06-13
    ) {
      return $self->send_reaction($r->{reaction}, {
        channel   => $e->transport_data->{channel},
        timestamp => $e->transport_data->{ts},
      });
    }
  }

  return $self->_send_rich_text($channel, $alts->{slack}, $alts)
    if $alts->{slack};

  return $self->_send_plain_text($channel, $text);
}

async sub send_reaction ($self, $reaction, $arg) {
  my $remove = $reaction =~ s/^-//;

  my $http_res = await $self->api_call(
    ($remove ? 'reactions.remove' : 'reactions.add'),
    {
      name      => $reaction,
      channel   => $arg->{channel},
      timestamp => $arg->{timestamp},
    }
  );

  my $res = decode_json($http_res->decoded_content);

  return {
    type => 'slack',
    transport_data => $res,
  };
}

sub _send_plain_text ($self, $channel, $text) {
  # chat.postMessage is quite happy to send to a USER address
  # (U[...]), but we need to send to a DM address (D[...])
  if ($channel =~ /^U/) {
    $channel = $self->dm_channel_for_address($channel);
  }

  my %args = (
    channel => $channel,
    as_user => \1,
    text    => $text,
  );

  my $http_future = $self->api_call('chat.postMessage', \%args);

  return $http_future;
}

async sub _send_rich_text ($self, $channel, $rich, $alts) {
  my %args = (
    ($alts->{slack_postmessage_args} ? $alts->{slack_postmessage_args}->%* : ()),
    channel => $channel,
    as_user => \1,
  );

  if (blessed $rich && $rich->isa('Slack::BlockKit::BlockCollection')) {
    $args{blocks} = $rich->as_struct;
  } elsif (!blessed $rich && ref $rich eq 'HASH') {
    %args = (%$rich, %args);
  } elsif (!ref $rich) {
    $args{text} = $rich;
  } else {
    $Logger->log_fatal([ 'got unexpected slack alt: %s', $rich ]);
  }

  my $http_res = eval { await $self->api_call('chat.postMessage', \%args) };

  unless ($http_res) {
    my $error = $@;
    $Logger->log([ "error with chat.postMessage: %s", $error ]);
    return await Future->fail($error);
  }

  my $payload = eval {
    decode_json($http_res->decoded_content(charset => undef));
  };

  unless ($payload) {
    my $error = $@;

    $Logger->log([
      "chat.postMessage did not return JSON in %s reply",
      $http_res->code,
    ]);

    die $error;
  }

  return {
    type => 'slack',
    transport_data => $payload,
  };
}

async sub send_file ($self, $channel, $filename, $content, $title = undef) {
  # Sending a file is a three step process:
  # 1. GET an upload url (files.getUploadURLExternal)
  # 2. POST the file to the upload url ($uploadurl)
  # 3. POST to complete the upload (files.completeUploadExternal)

  # step 1:
  my $u = URI->new($self->_api_url('files.getUploadURLExternal'));
  $u->query_param(filename => $filename);
  $u->query_param(length => (length $content));

  my $get_upload_res = await $self->hub->http_client->GET(
    $u,
    content_type => 'application/x-www-form-urlencoded',
    headers => [
      $self->_api_auth_header,
    ],
  );

  my $json = decode_json($get_upload_res->content);
  die "Could get upload url to send file to slack: " . $json->{error}
    unless $json->{ok};

  my $post_content_res = await $self->hub->http_client->POST(
    $json->{upload_url},
    $content,
    content_type => 'application/x-www-form-urlencoded',
  );

  die "Could not send file to slack: " . $post_content_res->content
    unless $post_content_res->is_success;

  # step 3:
  my $json_args = encode_json({
    channel_id => $channel,
    files      => [{
      id => $json->{file_id},
      defined_kv(title => $title),
    }],
  });

  # The docs say application/x-www-form-urlencoded
  # OR application/json but the former does not work
  my $post_complete_res = await $self->hub->http_client->POST(
    URI->new($self->_api_url('files.completeUploadExternal')),
    $json_args,
    content_type => 'application/json; charset=utf-8',
    headers => [
      $self->_api_auth_header,
    ],
  );

  $json = decode_json($post_complete_res->content);
  die "Could not finalise upload file to slack: " . $json->{error}
    unless $json->{ok};

  return;
}

sub _api_url ($self, $method) {
  return "https://slack.com/api/$method";
}

sub _api_auth_header ($self) {
  return (Authorization => 'Bearer ' . $self->api_key);
}

sub _privileged_api_auth_header ($self) {
  return (Authorization => 'Bearer ' . $self->privileged_api_key);
}

# This returns a Future. If you're just posting or something, you can just let
# it complete whenever. If you're retrieving data, you probably want to do
# something like slack_call($method, {})->on_done(sub { do_something }).
sub api_call ($self, $method, $arg = {}, %extra) {
  my $url = $self->_api_url($method);

  return $self->_form_encoded_api_call($url, $arg, %extra)
    if delete $arg->{form_encoded};

  my $json = encode_json($arg);

  my @auth = $extra{privileged}
           ? $self->_privileged_api_auth_header
           : $self->_api_auth_header;

  return Future->wrap($self->hub->http_client->POST(
    URI->new($url),
    $json,
    content_type => 'application/json; charset=utf-8',
    headers => [
      @auth,
    ],
  ));
}

# I mean honestly, slack.
sub _form_encoded_api_call ($self, $url, $arg, %extra) {
  return Future->wrap($self->hub->http_client->POST(
    URI->new($url),
    [ %$arg ],
    # content_type => 'application/json; charset=utf-8',
    headers => [
      $self->_api_auth_header,
    ],
  ));
}

has _unknown_user_ids => (
  is      => 'ro',
  isa     => 'HashRef',
  lazy    => 1,
  default => sub { {} },
);

# The user cache is a hash of what users.list told us, keyed on Slack user id,
# with the same members Slack sends: id, name, profile, and so on.
sub _update_user ($self, $user) {
  return unless $user && $user->{id};

  # If we haven't loaded the users yet, we'll get this one when we do.
  return unless $self->_has_users;

  # See the comment in reload_users about why we do this.
  $user->{name} = $self->own_name
    if $self->own_id && $user->{id} eq $self->own_id;

  $self->users->{ $user->{id} } = $user;
  delete $self->_unknown_user_ids->{ $user->{id} };

  $Logger->log([ "updated Slack user %s (%s)", $user->{id}, ($user->{name} // "no name") ]);

  return;
}

# We can't turn an unknown user id into a name without asking Slack, we can't
# ask Slack without waiting, and ->username gets called from places that can't
# wait, like an s///e over the text of a message.  So: ask in the background,
# and be right the next time somebody asks us.  We only ask once per id,
# because plenty of the ids we'll see -- apps, and people from other
# workspaces we share a channel with -- are not users we can ever look up.
# -- rjbs, 2026-08-19
sub _start_learning_about_user ($self, $id) {
  return if $self->_unknown_user_ids->{$id}++;

  $Logger->log([ "asking Slack about unknown user %s", $id ]);

  my $f = $self->_api_data('users.info', { user => $id, form_encoded => 1 })
    ->then(sub ($res) {
      $self->_update_user($res->{user});
      return Future->done;
    })
    ->else(sub (@error) {
      $Logger->log([ "couldn't look up Slack user %s: %s", $id, ($error[0] // "unknown error") ]);
      return Future->done;
    });

  $f->retain;

  return;
}

sub username ($self, $id) {
  return '<nobody>' unless defined $id;

  my $users = $self->users;

  # This stinks!  Sometimes we try to decode an event before we have finished
  # initializing the users structure.  This really shouldn't happen, but we
  # recently flew very close to the sun.  In a perfect world, we'd make it
  # possible to sequence on this, but it isn't.  So we have this silly
  # fallback… -- rjbs, 2021-12-21
  #
  # …and it wasn't enough, because it only fired when we had *no* users at
  # all.  Much more often, we have a users hash that predates the user we're
  # asking about, and then we'd return undef, and warn.  Also, we must not
  # deref $users->{$id} without checking, or we autovivify a nameless user
  # into the cache on every miss. -- rjbs, 2026-08-19
  unless ($users && $users->{$id}) {
    $self->_start_learning_about_user($id) if $users;
    return "<unknown user $id>";
  }

  return $users->{$id}{name} // "<nameless user $id>";
}

sub dm_channel_for_user ($self, $user, $channel) {
  my $identity = $user->identity_for($channel->name);
  unless ($identity) {
    $Logger->log([
      "No known identity for %s for channel %s",
      $user->username,
      $self->name,
    ]);

    return;
  }

  return $self->dm_channel_for_address($identity);
}

sub dm_channel_for_address ($self, $slack_id) {
  my $channel_id = $self->dm_channel_for($slack_id);
  return $channel_id if $self->is_known_dm_channel($slack_id);

  # look it up!
  my $res = $self->api_call('conversations.open', {
    users => $slack_id,
  })->get;

  return unless $res->is_success;

  my $json = decode_json($res->decoded_content(charset => undef));

  $channel_id = $json->{ok}                       ? $json->{channel}->{id}
              : $json->{error} eq 'cannot_dm_bot' ? undef
              : '0E0';

  if (defined $channel_id && $channel_id eq '0E0') {
    $Logger->log([
      "weird error from slack: %s",
      $json,
    ]);
    return;
  }

  # don't look it up again!
  $self->dm_channels->{$slack_id} = $channel_id;
  return $channel_id;
}

# Slack will tell us "no" in a bunch of different ways: an HTTP error, or a
# 200 response with ok=false in it, or (when it's really unhappy) a body that
# isn't JSON at all.  However it does it, the important thing is that we don't
# install the resulting nonsense into one of our caches, because we'll then
# believe it until we're restarted. -- rjbs, 2026-08-19
async sub _api_data ($self, $method, $arg = {}) {
  my $http_res = await $self->api_call($method, $arg);

  my $data = eval { decode_json($http_res->decoded_content(charset => undef)) };

  unless ($data) {
    die sprintf "%s failed: couldn't decode response (HTTP status %s)\n",
      $method, $http_res->code;
  }

  unless ($data->{ok}) {
    die sprintf "%s failed: %s (HTTP status %s)\n",
      $method, ($data->{error} // 'unknown error'), $http_res->code;
  }

  return $data;
}

# Every "list" method in the Slack API is paginated, and will hand us one page
# and let us go on believing that was all of them.  Once the workspace outgrew
# a single page, everyone we never fetched became someone we could never name.
# -- rjbs, 2026-08-19
async sub _api_data_pages ($self, $method, $arg, $key) {
  my @items;
  my $cursor;

  # Slack shouldn't hand us cursors forever, but if it does, we would rather
  # have a partial list than an infinite loop.
  my $max_pages = 20;

  for my $page (1 .. $max_pages) {
    my $res = await $self->_api_data($method, {
      limit => 200,
      %$arg,
      defined_kv(cursor => $cursor),
      form_encoded => 1,
    });

    unless ($res->{$key}) {
      die "$method failed: no '$key' in the response\n";
    }

    push @items, $res->{$key}->@*;

    $cursor = $res->{response_metadata}{next_cursor};
    undef $cursor unless defined $cursor && length $cursor;

    unless ($cursor) {
      $Logger->log_debug([ "%s: fetched %s %s in %s page(s)",
        $method, 0+@items, $key, $page ]);
      return @items;
    }
  }

  $Logger->log([
    "%s: giving up after %s pages, but Slack says there are more %s",
    $method, $max_pages, $key,
  ]);

  return @items;
}

sub readiness ($self) {
  Future->needs_all(
    map {; my $m = "load_$_"; $self->$m }
      qw( users channels group_conversations )
  );
}

# Each of these things has a load_X, meaning "make sure we have X", and a
# reload_X, meaning "go get X again, right now".  Only the load_X form is
# cheap to call over and over, and only the reload_X form will ever notice
# that the Slack workspace has changed since we started up. -- rjbs, 2026-08-19
async sub load_users ($self) {
  return if $self->_has_users;
  return await $self->reload_users;
}

async sub reload_users ($self) {
  my @members = await $self->_api_data_pages(
    'users.list',
    { presence => 0 },
    'members',
  );

  my %users = map { $_->{id} => $_ } @members;

  # An empty user list is not a thing that can happen in a workspace that
  # contains, at the very least, us.  If we get one, something has gone wrong
  # in a way Slack didn't admit to, and installing it would leave us unable to
  # name anybody at all. -- rjbs, 2026-08-19
  die "users.list failed: no users in the response\n" unless %users;

  # See comment in _register_slack_rtm: here, we coerce our username to be
  # our ->own_name, because decode_slack_formatting converts @U12345 into
  # usernames. -- michael, 2019-06-04
  if (my $me = $users{ $self->own_id }) {
    $me->{name} = $self->own_name;
  } else {
    $Logger->log([ "we're missing from our own users.list; own id is %s", $self->own_id ]);
  }

  $self->_set_users(\%users);
  $Logger->log("Slack users loaded");
  return;
}

async sub load_channels ($self) {
  return if $self->_has_channels;
  return await $self->reload_channels;
}

async sub reload_channels ($self) {
  my @channels = await $self->_api_data_pages(
    'conversations.list',
    { exclude_archived => 'true', types => 'public_channel' },
    'channels',
  );

  $self->_set_channels({
    map { $_->{id}, $_ } @channels
  });

  $Logger->log("Slack channels loaded");

  return;
}

async sub load_group_conversations ($self) {
  return if $self->_has_group_conversations;
  return await $self->reload_group_conversations;
}

async sub reload_group_conversations ($self) {
  my @conversations = await $self->_api_data_pages(
    'conversations.list',
    { types => 'mpim,private_channel' },
    'channels',
  );

  $self->_set_group_conversations({
    map { $_->{id},  $_ } @conversations
  });

  $Logger->log("Slack group conversations loaded");

  return;
}

sub group_conversation_name ($self, $id) {
  my $conversation;

  unless ($conversation = $self->group_conversations->{$id}) {
    # A new group chat materialized perhaps?
    unless (eval { $self->reload_group_conversations->get; 1 }) {
      $Logger->log("error reloading Slack group conversations: $@");
    }

    $conversation = $self->group_conversations->{$id};
  }

  return 'group' unless $conversation;

  return $conversation->{name} || 'group';
}

async sub reload_dm_channels ($self) {
  my @ims = await $self->_api_data_pages(
    'conversations.list',
    { exclude_archived => 'true', types => 'im' },
    'channels',
  );

  $self->_set_dm_channels({
    map { $_->{user}, $_->{id} } @ims
  });

  $Logger->log("Slack dm channels loaded");

  return;
}

1;
