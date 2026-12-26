#!/usr/bin/env perl
use 5.040;
use warnings FATAL => 'all';
use re '/aasx';

use Test2::V0;
use Test2::Plugin::NoWarnings;

use Capture::Tiny qw{capture_merged};
use File::Temp    qw{tempdir};
use FindBin       ();
use Mojo::File    ();

# bin/build_service is a shell script, so this runs a copy of it beside a copy
# of the unit template, with fakes of sudo, systemctl and systemd-creds first on
# the PATH.  The fakes run as this user and write only into the temporary
# directory, and TPSGI_UNITDIR and TPSGI_CREDSTORE keep the script out of
# /usr/lib and /etc.

my $root = Mojo::File->new($FindBin::Bin)->dirname;

sub fake_checkout {
    my $dir = Mojo::File->new( tempdir( CLEANUP => 1 ) )->realpath;
    foreach my $sub (qw{bin service fakebin units credstore}) {
        $dir->child($sub)->make_path;
    }
    chmod 0755, $root->child(qw{bin build_service})->copy_to( $dir->child(qw{bin build_service}) );
    $root->child(qw{service tpsgi.tmpl})->copy_to( $dir->child(qw{service tpsgi.tmpl}) );

    my %fake = (
        sudo            => qq{#!/bin/sh\nexec "\$@"\n},
        systemctl       => qq{#!/bin/sh\necho "\$@" >> '$dir/systemctl.log'\n},
        'systemd-creds' => qq{#!/bin/sh\ncase "\$1" in has-tpm2) echo no ;; encrypt) cat > "\$4" ;; esac\n},
    );
    foreach my $name ( keys %fake ) {
        chmod 0755, $dir->child( fakebin => $name )->spew( $fake{$name} );
    }
    return $dir;
}

sub build_service ( $dir, @args ) {
    local $ENV{PATH}            = "$dir/fakebin:$ENV{PATH}";
    local $ENV{TPSGI_UNITDIR}   = "$dir/units";
    local $ENV{TPSGI_CREDSTORE} = "$dir/credstore";
    my $exit;
    my $out = capture_merged { $exit = system( "$dir/bin/build_service", @args ) >> 8 };    ## no critic (ProhibitShellDispatch) -- the script under test is a shell script
    return ( $exit, $out );
}

sub reloads ($dir) {
    my $log = $dir->child('systemctl.log');
    return -e $log ? scalar grep { $_ eq 'daemon-reload' } split /\n/, $log->slurp : 0;
}

subtest 'with a domain, it links the unit and reloads systemd' => sub {
    my $dir  = fake_checkout();
    my $unit = $dir->child(qw{service tpsgi.service});
    my $link = $dir->child(qw{units tpsgi.test.test.service});

    my ( $exit, $out ) = build_service( $dir, 'tpsgi.test.test' );
    is( $exit, 0, 'build_service succeeds' ) or diag $out;
    ok( -e $unit, 'it writes service/tpsgi.service' );
    ok( -l $link, 'it makes $domain.service in the unit directory a link' ) or diag $out;
    is( readlink($link), "$unit", 'the link points at the unit that it wrote' );
    is( reloads($dir),   1,       'it reloads systemd once' ) or diag $out;

    ( $exit, $out ) = build_service( $dir, 'tpsgi.test.test' );
    is( $exit,           0,       'a second run succeeds, with the link already there' ) or diag $out;
    is( readlink($link), "$unit", 'and the link still points at the unit' );
    is( reloads($dir),   2,       'and it reloads systemd again' );
};

subtest 'without a domain, it only writes the unit' => sub {
    my $dir = fake_checkout();

    my ( $exit, $out ) = build_service($dir);
    is( $exit, 0, 'build_service succeeds' ) or diag $out;
    ok( -e $dir->child(qw{service tpsgi.service}), 'it writes service/tpsgi.service' );
    is( $dir->child('units')->list->size, 0, 'it links nothing into the unit directory' );
    is( reloads($dir),                    0, 'it does not reload systemd' );
    like( $out, qr{No \s domain \s given}, 'it says that it did not link the unit' );
};

subtest 'a domain with a slash is refused' => sub {
    my $dir = fake_checkout();

    my ( $exit, $out ) = build_service( $dir, '../tpsgi.test.test' );
    isnt( $exit, 0, 'build_service fails' );
    ok( !-e $dir->child(qw{service tpsgi.service}), 'before it writes the unit' );
    is( $dir->child('units')->list->size, 0, 'and links nothing' ) or diag $out;
};

subtest 'a link that fails stops the script before the reload' => sub {
    my $dir = fake_checkout();
    chmod 0555, $dir->child('units');

    my ( $exit, $out ) = build_service( $dir, 'tpsgi.test.test' );
    chmod 0755, $dir->child('units');
    isnt( $exit, 0, 'build_service fails' );
    is( reloads($dir), 0, 'and does not reload systemd' ) or diag $out;
};

done_testing;
