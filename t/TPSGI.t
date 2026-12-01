#!/usr/bin/env perl
use 5.040;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use Test2::V0;
use Test2::Plugin::NoWarnings;

use Cwd                    ();
use File::Path             ();
use File::Temp             qw{tempdir};
use IO::Uncompress::Gunzip ();
use Mojo::File             ();
use Test::MockModule;

use FindBin::libs;

use TPSGI;

# Every line the log gets, so a test can ask whether the reason for a 500 is
# among them.
package Test::Logger::Capture {
    use parent qw{Log::Dispatch::Output};

    our @lines;

    sub new {
        my ( $class, %p ) = @_;
        my $self = bless {}, $class;
        $self->_basic_init( name => 'capture', min_level => $p{min_level} );
        return $self;
    }

    sub log_message {
        my ( $self, %p ) = @_;
        push( @lines, $p{message} );
        return;
    }
}
local $INC{'Test/Logger/Capture.pm'} = __FILE__;

my $dir     = tempdir( CLEANUP => 1 );
my %options = (
    log_name => "$dir/tpsgi.log",
    log_dir  => $dir,
    verbose  => 0,
    loggers  => ['Test::Logger::Capture'],
);

sub fake_env {

    # The fake psgi.errors, which the caller keeps open.
    open( my $errors, '>', \my $written ) or die "Cannot open a scalar: $!";    ## no critic (RequireBriefOpen)
    return ( { 'psgi.errors' => $errors }, \$written );
}

# TPSGI builds its log once per process, so this has to run before anything
# else here builds it: a logger that will not load is only a failure the first
# time.
subtest 'cannot_start, when building the log is what failed' => sub {
    my ( $env, $written ) = fake_env();
    my $res;
    ok(
        lives { $res = TPSGI::cannot_start( "Could not load Bogus.pm!\n", $env, %options, loggers => ['Bogus::Logger::That::Is::Not'] ) },
        'a logger that will not load does not turn the 500 into an exception'
    ) or note $@;
    is( $res->[0], 500, 'it still answers 500' );
    like( $$written, qr/Could[ ]not[ ]load[ ]Bogus\.pm/, 'and psgi.errors still gets the reason' );
};

subtest 'cannot_start' => sub {
    local @Test::Logger::Capture::lines;
    my ( $env, $written ) = fake_env();

    my $res = TPSGI::cannot_start( "Could not load Bogus.pm!\nCan't locate Bogus/Dep.pm in \@INC\n", $env, %options );
    is( $res->[0], 500, 'answers 500' );
    like( $$written, qr/Can't[ ]locate[ ]Bogus\/Dep\.pm/, 'psgi.errors gets the whole reason' );
    my $reason = qr/Could[ ]not[ ]load[ ]Bogus[.]pm!/;
    like( \@Test::Logger::Capture::lines, bag { item qr/Could[ ]not[ ]start:[ ]$reason\nCan't[ ]locate/; etc() }, 'and so does the log' );

    ok( lives { TPSGI::cannot_start( "no env\n", undef, %options ) }, 'a missing env is not a second failure' ) or note $@;
};

subtest 'cannot_start retires the worker' => sub {
    my ($env) = fake_env();
    $env->{'psgix.harakiri'} = 1;
    TPSGI::cannot_start( "Could not load Bogus.pm!\n", $env, %options );
    ok( $env->{'psgix.harakiri.commit'}, 'a server that can retire the worker is told to' );

    ($env) = fake_env();
    TPSGI::cannot_start( "Could not load Bogus.pm!\n", $env, %options );
    ok( !exists $env->{'psgix.harakiri.commit'}, 'a server that cannot is not asked to' );
};

subtest 'cannot_start answers with a page' => sub {
    my $error = "Could not load Bogus.pm!\nCan't locate <Bogus/Dep.pm> in \@INC & \"elsewhere\"\n";

    my $res  = TPSGI::cannot_start( $error, ( fake_env() )[0], %options );
    my %head = @{ $res->[1] };
    is( $head{'Content-type'}, 'text/html', 'in HTML' );
    like( $res->[2][0], qr/<h1>Internal[ ]Server[ ]Error<\/h1>/, 'saying what happened' );
    unlike( $res->[2][0], qr/Bogus/, 'and, without TPSGI_DEBUG, not why' );

    local $TPSGI::debug = 1;
    $res = TPSGI::cannot_start( $error, ( fake_env() )[0], %options );
    my $escaped = q{Can't locate &#60;Bogus/Dep.pm&#62; in @INC &#38; &#34;elsewhere&#34;};
    isnt( index( $res->[2][0], $escaped ), -1, 'with TPSGI_DEBUG, the error, escaped' );
    unlike( $res->[2][0], qr/<Bogus/, 'none of it read as markup' );
};

subtest 'app, when the request dies' => sub {
    local @Test::Logger::Capture::lines;
    my ( $env, $written ) = fake_env();

    my $mock = Test::MockModule->new( 'TPSGI', no_auto => 1 );
    $mock->redefine( respond => sub { die "Can't locate Bogus/Dep.pm in \@INC\n" } );

    my $tpsgi = bless( { %options, ip => '0.0.0.0' }, 'TPSGI' );
    my $res   = $tpsgi->app($env);

    is( $res->[0], 500, 'answers 500' );
    like( $$written,                      qr/Can't[ ]locate[ ]Bogus\/Dep\.pm/,                                         'psgi.errors gets the reason' );
    like( \@Test::Logger::Capture::lines, bag { item qr/Request[ ]failed:[ ]Can't[ ]locate[ ]Bogus\/Dep\.pm/; etc() }, 'and so does the log, not just that a 500 happened' );
};

subtest 'serve_ranges' => sub {
    local @Test::Logger::Capture::lines;
    my $tpsgi = bless( { %options, ip => '0.0.0.0' }, 'TPSGI' );

    my $file = "$dir/ten-bytes";
    Mojo::File->new($file)->spew('0123456789');
    my %args = ( size => 10, headers => { 'Content-type' => 'text/plain' }, fullpath => '/ten-bytes' );

    open( my $fh, '<', $file ) or die "Cannot read $file: $!";
    my $res = $tpsgi->serve_ranges( $fh, [ [ 0, 4 ] ], %args );
    is( ref $res,                                               'CODE', 'a range inside the file is streamed' );
    is( [ grep { /GET[ ]416/ } @Test::Logger::Capture::lines ], [],     'and not logged as a 416' );
    close($fh) or die "Cannot close: $!";

    open( $fh, '<', $file ) or die "Cannot read $file: $!";
    $res = $tpsgi->serve_ranges( $fh, [ [ 0, 4 ], [ 20, 25 ] ], %args );
    is( $res->[0], 416, 'a range past the end is refused' );
    like( \@Test::Logger::Capture::lines, bag { item qr/GET[ ]416[ ]\/ten-bytes/; etc() }, 'and logged as a 416' );
    close($fh) or die "Cannot close: $!";
};

# The status, the headers and the body that a Range header gets for a file of
# ten bytes.
sub range_answer ($range) {
    my $tpsgi = bless( { %options, ip => '0.0.0.0' }, 'TPSGI' );
    my $file  = "$dir/ten-bytes";
    Mojo::File->new($file)->spew('0123456789');

    open( my $fh, '<', $file ) or die "Cannot read $file: $!";
    my $res = $tpsgi->serve_ranges( $fh, [ TPSGI::parse_ranges( { HTTP_RANGE => $range } ) ], size => 10, headers => { 'Content-type' => 'text/plain' }, fullpath => '/ten-bytes' );
    if ( ref $res eq 'ARRAY' ) {
        close($fh) or die "Cannot close: $!";
        return ( $res->[0], { @{ $res->[1] } }, undef );
    }

    my ( $status, %headers );
    my $body   = q{};
    my $writer = mock {} => ( add => [ write => sub ( $, $chunk ) { $body .= $chunk }, close => sub { } ] );
    $res->( sub ($head) { ( $status, %headers ) = ( $head->[0], @{ $head->[1] } ); return $writer } );
    return ( $status, \%headers, $body );
}

subtest 'serve_ranges, with a suffix range' => sub {
    my $answer = \&range_answer;

    my ( $status, $headers, $body ) = $answer->('bytes=-3');
    is( $status,                      206,            'bytes=-3 is a 206' );
    is( $body,                        '789',          'of the last three bytes' );
    is( $headers->{'Content-Range'},  'bytes 7-9/10', 'which Content-Range names' );
    is( $headers->{'Content-Length'}, 3,              'and Content-Length counts' );

    ( $status, $headers, $body ) = $answer->('bytes=-50');
    is( [ $status, $body, $headers->{'Content-Range'} ], [ 206, '0123456789', 'bytes 0-9/10' ], 'a suffix longer than the file is the whole file' );

    is( ( $answer->('bytes=-0') )[0],      416, 'bytes=-0 asks for nothing, so it is a 416' );
    is( ( $answer->('bytes=-') )[0],       416, 'bytes=- is a 416' );
    is( ( $answer->('bytes=abc-def') )[0], 416, 'and so is a range of words, which does not die' );
};

subtest 'serve_ranges, with a range past the end of the file' => sub {
    my ( $status, $headers, $body ) = range_answer('bytes=0-1048575');
    is( $status,                      206,            'a range that ends past the file is a 206' );
    is( $body,                        '0123456789',   'of the bytes up to the end' );
    is( $headers->{'Content-Range'},  'bytes 0-9/10', 'which Content-Range names, ending at the last byte' );
    is( $headers->{'Content-Length'}, 10,             'and Content-Length counts' );

    ( $status, $headers, $body ) = range_answer('bytes=8-20');
    is( [ $status, $body, @{$headers}{qw{Content-Range Content-Length}} ], [ 206, '89', 'bytes 8-9/10', 2 ], 'a range that starts inside the file ends at its last byte' );

    ( $status, $headers, $body ) = range_answer('bytes=9-9');
    is( [ $status, $body ], [ 206, '9' ], 'the last byte alone is a 206' );

    is( ( range_answer('bytes=10-19') )[0], 416, 'a range that starts at the size is a 416' );
    is( ( range_answer('bytes=10-') )[0],   416, 'and so is one with no end' );

    ( $status, $headers, $body ) = range_answer('bytes=0-1,8-50');
    is( $status, 206, 'several ranges, one past the end, are a 206' );
    like( $body, qr/Content-Range:[ ]bytes[ ]8-9\/10\n\n89\n/, 'whose part names the range up to the last byte' );
    is( $headers->{'Content-Length'}, length $body, 'and Content-Length is the length of the body' );
};

# Writes a router module into $dir, and returns its name relative to $dir.
sub write_router {
    my ( $package, $body ) = @_;
    Mojo::File->new("$dir/$package.pm")->spew("package $package;\nuse 5.040;\n$body\n1;\n");
    return "$package.pm";
}

my %new_options = (
    %options,
    user      => scalar getpwuid($>),
    http_user => scalar getgrgid( ( getpwuid($>) )[3] ),
    tpsgi_dir => $dir,
);

subtest 'new' => sub {
    my $stale = write_router( 'StaleRouter', q{our @routes = ( '/x' => { method => 'GET', callbacks => { '*' => sub { } } } );} );
    like(
        dies { TPSGI->new( %new_options, routers => [$stale] ) },
        qr/StaleRouter[.]pm[ ]defines[ ]\@routes[ ]and[ ]no/,
        'a router that still has @routes dies as it loads'
    );

    my $router = write_router( 'GoodRouter', <<~'ROUTER' );
        our %openapi = (
            openapi => '3.0.3',
            info    => { title => 'good', version => '1' },
            paths   => {
                '/post/{slug}' => {
                    get => {
                        'x-tpsgi-callback' => sub { },
                        'x-tpsgi-data'     => { from => 'data' },
                        parameters         => [
                            { name => 'slug',  in => 'path',  required => true, schema => { type => 'string' } },
                            { name => 'limit', in => 'query', schema   => { type => 'integer' } },
                        ],
                        responses => { 200 => { description => 'ok' } },
                    },
                },
                '/cgi' => {
                    get => {
                        'x-tpsgi-callback' => sub { return [ 200, [], [ $ENV{QUERY_STRING} ] ] },
                        'x-tpsgi-env'      => true,
                        responses          => { 200 => { description => 'ok' } },
                    },
                },
                '/echo/{slug}' => {
                    get => {
                        'x-tpsgi-callback' => sub {
                            my ( $tpsgi, $query ) = @_;
                            my $input = join( ',', map { "$_=$query->{input}{$_}" } sort keys( %{ $query->{input} } ) );
                            return [ 200, [], [ $input, join( ',', grep { exists $query->{$_} } qw{slug limit from} ) ] ];
                        },
                        'x-tpsgi-data' => { from => 'data' },
                        parameters     => [
                            { name => 'slug',  in => 'path',  required => true, schema => { type => 'string' } },
                            { name => 'limit', in => 'query', schema   => { type => 'integer' } },
                        ],
                        responses => { 200 => { description => 'ok' } },
                    },
                },
                '/plain' => {
                    post => {
                        'x-tpsgi-callback' => sub { return [ 200, [], ['ok'] ] },
                        responses          => { 200 => { description => 'ok' } },
                    },
                },
            },
        );
        ROUTER
    my $first = TPSGI->new( %new_options, routers => [$router] );
    is( $first->routes->match( 'GET', '/post/hello' )->{template}, '/post/{slug}', 'a router with %openapi routes' );
    ref_is( TPSGI->new( %new_options, routers => [$router] )->routes, $first->routes, 'and the next request in the worker reuses the router' );

    my $gid_zero = getgrgid(0);
    is( TPSGI->new( %new_options, http_user => $gid_zero, routers => [$router] )->{gid}, 0, "an http_user whose group is gid 0 ($gid_zero) is a group, not a missing one" );
    like(
        dies { TPSGI->new( %new_options, http_user => 'bogus-no-such-group', routers => [$router] ) },
        qr/No[ ]such[ ]user[ ]bogus-no-such-group/,
        'an http_user with no group dies'
    );
};

subtest 'extract_input' => sub {
    my $tpsgi = TPSGI->new( %new_options, routers => ['GoodRouter.pm'] );
    my $env   = { REQUEST_METHOD => 'GET' };
    my $cafe  = "caf\N{LATIN SMALL LETTER E WITH ACUTE}";

    my $query = $tpsgi->extract_input( "/post/$cafe", $tpsgi->routes->match( 'GET', "/post/$cafe" ), $env );
    is( $query->{slug}, $cafe,  'a path parameter, outside ASCII too, is in the query' );
    is( $query->{from}, 'data', 'and so is x-tpsgi-data' );

    $query = $tpsgi->extract_input( '/post/x', $tpsgi->routes->match( 'GET', '/post/x' ), { %$env, QUERY_STRING => 'limit=5' } );
    is( $query->{limit}, 5,   'the query string is in the query' );
    is( $query->{slug},  'x', 'beside the path parameter' );

    local @Test::Logger::Capture::lines;
    my $res = $tpsgi->extract_input( '/post/x', $tpsgi->routes->match( 'GET', '/post/x' ), { %$env, QUERY_STRING => 'limit=many' } );
    is( ref $res,  'ARRAY', 'a query that fails validation is an answer, not a query' );
    is( $res->[0], 400,     'a 400' );
    unlike( $res->[2][0], qr/integer/, 'which does not say why' );

    $res = $tpsgi->extract_input( '/post/x', $tpsgi->routes->match( 'GET', '/post/x' ), { %$env, QUERY_STRING => 'junk=1' } );
    is( $res->[0], 400, 'and so is one with a key that the operation does not declare' );

    $res = $tpsgi->extract_input( '/post/x', $tpsgi->routes->match( 'GET', '/post/x' ), { %$env, QUERY_STRING => 'slug=y' } );
    is( $res->[0], 400, 'even when the path declares it' );
};

subtest 'route' => sub {
    my $tpsgi = TPSGI->new( %new_options, routers => ['GoodRouter.pm'] );

    # The query that the callback of /post/x gets for $query_string.
    my $query_of = sub ($query_string) {
        my $match = $tpsgi->routes->match( 'GET', '/post/x' );
        my $got;
        $match->{callback} = sub ( $, $query ) { $got = $query; return [ 200, [], ['ok'] ] };
        my %env = ( REQUEST_METHOD => 'GET', ( defined $query_string ? ( QUERY_STRING => $query_string ) : () ) );
        $tpsgi->route( $match, \%env, fullpath => '/post/x', path => '/post/x', start => [ Time::HiRes::gettimeofday() ] );
        return $got;
    };

    my $query = $query_of->('limit=5');
    is( $query->{query_string}, 'limit=5', 'the callback gets the query string as the client sent it' );
    ok( $query->{has_query}, 'beside has_query' );

    is( $query_of->(undef)->{query_string}, q{}, 'a request without one gets an empty string, not undef' );
};

subtest 'extract_input, with a body' => sub {
    my $tpsgi = TPSGI->new( %new_options, routers => ['GoodRouter.pm'] );
    my $part  = qq{--x\r\nContent-Disposition: form-data; name="file"; filename="f.txt"\r\nContent-Type: text/plain\r\n\r\nhi\r\n--x--\r\n};
    my %env   = (
        REQUEST_METHOD => 'POST',
        CONTENT_TYPE   => 'multipart/form-data; boundary=x',
        CONTENT_LENGTH => length($part),
    );

    local @Test::Logger::Capture::lines;
    open( my $input, '<', \$part ) or die "Cannot open a scalar: $!";
    my $res = $tpsgi->extract_input( '/plain', $tpsgi->routes->match( 'POST', '/plain' ), { %env, 'psgi.input' => $input } );
    close($input) or die "Cannot close: $!";
    is( ref $res eq 'ARRAY' && $res->[0], 400, 'a file, to an operation with no requestBody, is a 400' );
};

subtest 'route' => sub {
    my $tpsgi = TPSGI->new( %new_options, routers => ['GoodRouter.pm'] );
    my $res   = $tpsgi->respond( { REQUEST_METHOD => 'GET', PATH_INFO => '/echo/x', REQUEST_URI => '/echo/x?limit=5', QUERY_STRING => 'limit=5', HTTP_HOST => 'test.test' } );
    is( $res->[0],    200,                        'answers' );
    is( $res->[2][0], 'from=data,limit=5,slug=x', 'with the query, the path and x-tpsgi-data in the input of the query' );
    is( $res->[2][1], '',                         'and none of them beside it' );
};

subtest 'route, in CGI mode' => sub {
    my $tpsgi = TPSGI->new( %new_options, routers => ['GoodRouter.pm'] );
    my $res   = $tpsgi->respond( { REQUEST_METHOD => 'GET', PATH_INFO => '/cgi', REQUEST_URI => '/cgi?anything=1', QUERY_STRING => 'anything=1', HTTP_HOST => 'test.test' } );
    is( $res->[0],    200,          'is not validated, so a key that nothing declares is no 400' );
    is( $res->[2][0], 'anything=1', 'and the CGI finds it in %ENV' );
};

subtest 'respond, with a method that the path does not have' => sub {
    my $tpsgi = TPSGI->new( %new_options, routers => ['GoodRouter.pm'] );
    my $res   = $tpsgi->respond( { REQUEST_METHOD => 'POST', PATH_INFO => '/post/x', REQUEST_URI => '/post/x', HTTP_HOST => 'test.test' } );
    is( $res->[0],                   405,         'is a 405' );
    is( { @{ $res->[1] } }->{Allow}, 'GET, HEAD', 'which names the methods it has' );
};

subtest 'is_cgi' => sub {
    my $oldcwd = Cwd::getcwd();
    chdir $dir or die "Could not chdir to $dir: $!";

    # Every one of these is executable, as a restore or a checkout can leave an asset.
    File::Path::make_path(qw{www/cgi-bin/v1.2 www/cgi-bin-other www/assets});
    foreach my $file (qw{www/cgi-bin/run www/cgi-bin/v1.2/run www/cgi-bin/style.css www/cgi-bin-other/run www/assets/upload.pl www/assets/run}) {
        open( my $fh, '>', $file ) or die "Could not write $file: $!";
        close($fh)                 or die "Could not close $file: $!";
        chmod( 0o755, $file )      or die "Could not chmod $file: $!";
    }

    my $none = bless( {}, 'TPSGI' );
    is( $none->is_cgi('www/cgi-bin/run'), 0, 'with no cgi_dirs, nothing runs as a CGI, whatever its mode' );

    my $tpsgi = bless( { cgi_dirs => [ 'www/cgi-bin/', 'www/missing' ] }, 'TPSGI' );
    is( $tpsgi->is_cgi('www/cgi-bin/run'),                 1, 'an executable inside a directory that cgi_dirs names runs, whatever slash ends the name' );
    is( $tpsgi->is_cgi('www//cgi-bin/run'),                1, 'and a path with a doubled slash is the same path' );
    is( $tpsgi->is_cgi('www/cgi-bin/v1.2/run'),            1, 'and a dot in a directory is no extension of the file' );
    is( $tpsgi->is_cgi('www/cgi-bin/style.css'),           0, 'but a file with no CGI extension there does not' );
    is( $tpsgi->is_cgi('www/assets/upload.pl'),            0, 'and an executable script outside them does not' );
    is( $tpsgi->is_cgi('www/assets/run'),                  0, 'nor an executable with no extension' );
    is( $tpsgi->is_cgi('www/cgi-bin-other/run'),           0, 'nor one in a directory that only starts with the same name' );
    is( $tpsgi->is_cgi('www/cgi-bin/../assets/upload.pl'), 0, 'nor one that a path climbs to out of a directory that cgi_dirs names' );
    is( $tpsgi->is_cgi(undef),                             0, 'and no file is no CGI' );

    chdir $oldcwd or die "Could not chdir back to $oldcwd: $!";
};

# The umask that service/tpsgi.tmpl gives the workers.
my $umask  = 0o027;
my ($egid) = split ' ', $);

sub mode_of ($path) {
    return sprintf( '%04o', ( stat $path )[2] & 0o7777 );
}

subtest 'save_render' => sub {
    my $tpsgi_dir = tempdir( CLEANUP => 1 );
    my $tpsgi     = bless( { %options, ip => '0.0.0.0', tpsgi_dir => $tpsgi_dir }, 'TPSGI' );

    my $old = umask $umask;
    $tpsgi->save_render(qw{/posts/ html <p>render</p>});
    umask $old;

    my $file = "$tpsgi_dir/www/static/posts/index.html";
    is( Mojo::File->new($file)->slurp,          '<p>render</p>',                    'writes the render under www/static' );
    is( mode_of($file),                         sprintf( '%04o', 0o666 & ~$umask ), 'a render takes its mode from the umask, and is no executable' );
    is( mode_of("$tpsgi_dir/www/static/posts"), sprintf( '%04o', 0o777 & ~$umask ), 'and so does a directory that it makes' );
    is( ( stat $file )[5],                      $egid,                              'and its group is the one the worker runs as, which the web server reads it through' );
};

subtest 'serve, when it links a file into the statics' => sub {
    my $tpsgi_dir = tempdir( CLEANUP => 1 );
    my $tpsgi     = bless( { %options, ip => '0.0.0.0', tpsgi_dir => $tpsgi_dir }, 'TPSGI' );

    my $oldcwd = Cwd::getcwd();
    chdir $tpsgi_dir or die "Could not chdir to $tpsgi_dir: $!";
    File::Path::make_path('www/deep');
    Mojo::File->new('www/deep/page.txt')->spew('page');

    my $old = umask $umask;
    my $res = $tpsgi->serve( '/deep/page.txt', 'www/deep/page.txt', [ Time::HiRes::gettimeofday() ], 0, [], 0, 1 );
    umask $old;
    chdir $oldcwd or die "Could not chdir back to $oldcwd: $!";

    is( $res->[0], 200, 'serves the file' );
    ok( -e "$tpsgi_dir/www/static/deep/page.txt", 'and links it into the statics' );
    is( mode_of("$tpsgi_dir/www/static/deep"), sprintf( '%04o', 0o777 & ~$umask ), 'a directory that it makes takes its mode from the umask' );
};

subtest 'serve, and compress_types' => sub {
    my $tpsgi_dir = tempdir( CLEANUP => 1 );
    my $oldcwd    = Cwd::getcwd();
    chdir $tpsgi_dir or die "Could not chdir to $tpsgi_dir: $!";
    File::Path::make_path('www');
    Mojo::File->new('www/page.txt')->spew( 'page ' x 100 );

    # The status, the headers as a hash, and the body as a string.
    my sub served ( $types, $deflate ) {
        my $tpsgi = bless( { %options, ip => '0.0.0.0', tpsgi_dir => $tpsgi_dir, compress_types => $types }, 'TPSGI' );
        my $res   = $tpsgi->serve( '/page.txt', 'www/page.txt', [ Time::HiRes::gettimeofday() ], 0, [], 0, $deflate );
        my $body  = ref $res->[2] eq 'ARRAY' ? join( q{}, @{ $res->[2] } ) : do { local $/ = undef; readline $res->[2] };
        return ( $res->[0], { @{ $res->[1] } }, $body );
    }

    my ( $code, $headers, $body ) = served( [], 1 );
    is( $code,                          200,           'by default, a client that takes gzip gets the file' );
    is( $headers->{'Content-Encoding'}, undef,         'uncompressed, so the proxy in front can compress it' );
    is( $body,                          'page ' x 100, 'as it is on disk' );
    ok( -e "$tpsgi_dir/www/static/page.txt", 'and the file is linked into the statics all the same' );

    ( $code, $headers, $body ) = served( ['text/plain'], 1 );
    is( $headers->{'Content-Encoding'}, 'gzip', 'a type that compress_types names is compressed' );
    IO::Uncompress::Gunzip::gunzip( \$body => \my $plain ) or die "gunzip failed\n";
    is( $plain,                       'page ' x 100, 'and unzips to the file' );
    is( $headers->{'Content-Length'}, length($body), 'with the length of what is sent' );

    is( ( served( ['TEXT/Plain'], 1 ) )[1]{'Content-Encoding'}, 'gzip', 'a type is named in any case' );
    is( ( served( ['text/css'],   1 ) )[1]{'Content-Encoding'}, undef,  'a type that it does not name is not compressed' );
    is( ( served( ['text/plain'], 0 ) )[1]{'Content-Encoding'}, undef,  'and a client that does not take gzip never gets it' );

    chdir $oldcwd or die "Could not chdir back to $oldcwd: $!";
};

subtest 'mime_type_from_name' => sub {
    is( TPSGI::mime_type_from_name('/bogus/clip.mp4'), 'video/mp4', 'an extension that Plack knows gives its type' );
    like( TPSGI::mime_type_from_name('/bogus/a.docx'), qr/wordprocessingml/, 'and one that only the extra types know' );
    is( TPSGI::mime_type_from_name('/watch'),         undef, 'a name with no extension gives none' );
    is( TPSGI::mime_type_from_name('/bogus/x.qqqzz'), undef, 'and so does an extension that nobody knows' );
};

subtest 'mime_type' => sub {
    my $mdir = tempdir( CLEANUP => 1 );
    Mojo::File->new("$mdir/notes.qqqzz")->spew("just some words\n");
    Mojo::File->new("$mdir/empty.qqqzz")->spew('');

    is( TPSGI::mime_type("$mdir/missing.mp4"), 'video/mp4',     'a known extension is enough, and the file is not read' );
    is( TPSGI::mime_type("$mdir/notes.qqqzz"), 'text/plain',    'an unknown extension gets the type from what is in the file' );
    is( TPSGI::mime_type("$mdir/empty.qqqzz"), 'inode/x-empty', 'an empty file has a type too, and is no error' );
    my $missing = dies { TPSGI::mime_type("$mdir/missing.qqqzz") };
    like( $missing, qr/(?-x:Cannot read \S+missing[.]qqqzz)/, 'a file that is not there, with nothing in its name to go by, dies with its name' );
    like( $missing, qr/(?-x:No such file or directory)/,      '...and the reason' );

    # root reads a file of any mode, so only another user can see the refusal.
    if ( $> != 0 ) {
        chmod( 0, "$mdir/notes.qqqzz" ) or die "chmod: $!";
        like( dies { TPSGI::mime_type("$mdir/notes.qqqzz") }, qr/(?-x:Permission denied)/, 'and so does a file that this user cannot read' );
    }
};

subtest 'serve, and the type of the file' => sub {
    my $tpsgi_dir = tempdir( CLEANUP => 1 );
    my $tpsgi     = bless( { %options, ip => '0.0.0.0', tpsgi_dir => $tpsgi_dir }, 'TPSGI' );
    my $oldcwd    = Cwd::getcwd();
    chdir $tpsgi_dir or die "Could not chdir to $tpsgi_dir: $!";
    File::Path::make_path('www');
    Mojo::File->new('www/notes.qqqzz')->spew("just some words\n");
    Mojo::File->new('www/blob.qqqzz')->spew( pack( q{C*}, 0, 1, 2, 255, 254, 0, 16 ) x 64 );

    # The status and the headers as a hash, or what serve() died of.
    my sub served ($path) {
        my $res;
        my $died = dies { $res = $tpsgi->serve( "/$path", $path, [ Time::HiRes::gettimeofday() ], 0, [], 0, 0 ) };
        return ( $died, $res && $res->[0], $res && { @{ $res->[1] } } );
    }

    my ( $died, $code, $headers ) = served('www/notes.qqqzz');
    is( $headers->{'Content-type'}, 'text/plain', 'a text file whose extension is unknown is sent as text, as libmagic says' );
    ( $died, $code, $headers ) = served('www/blob.qqqzz');
    is( $headers->{'Content-type'}, 'application/octet-stream', 'and a binary one as a blob, rather than as text' );

    for my $missing (qw{www/missing.txt www/missing.qqqzz}) {
        ( $died, $code ) = served($missing);
        is( $died, undef, "$missing, which is not there, does not die" );
        is( $code, 404,   '...and is a 404' );
    }

    # root reads a file of any mode, so only another user can see the refusal.
    if ( $> != 0 ) {
        chmod( 0, 'www/notes.qqqzz' ) or die "chmod: $!";
        ( $died, $code ) = served('www/notes.qqqzz');
        is( $died, undef, 'a file that this user cannot read, and whose type only its contents can say, does not die' );
        is( $code, 403,   '...and is a 403' );
    }

    chdir $oldcwd or die "Could not chdir back to $oldcwd: $!";
};

subtest 'respond, with a path that climbs out of www/' => sub {
    my $tpsgi = TPSGI->new( %new_options, routers => ['GoodRouter.pm'] );
    my $ask   = sub ($path) { return $tpsgi->respond( { REQUEST_METHOD => 'GET', PATH_INFO => $path, REQUEST_URI => $path, HTTP_HOST => 'test.test' } ) };

    # respond() looks for a file under www/ of its cwd.
    my $oldcwd = Cwd::getcwd();
    File::Path::make_path("$dir/www");
    open( my $fh, '>', "$dir/secret.txt" ) or die "Could not write $dir/secret.txt: $!";
    close($fh)                             or die "Could not close $dir/secret.txt: $!";
    chdir $dir                             or die "Could not chdir to $dir: $!";

    is( $ask->('/../secret.txt')->[0],      400, 'is a 400, rather than the file above www/' );
    is( $ask->('/a/../../secret.txt')->[0], 400, 'and so is one that climbs out further down' );
    is( $ask->('/no..such..file.txt')->[0], 404, 'but two dots inside a name are only a name' );

    chdir $oldcwd or die "Could not chdir back to $oldcwd: $!";
};

done_testing();
