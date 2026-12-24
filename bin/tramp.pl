#!/usr/bin/env perl

use v5.40;
use lib 'lib';
use Less::Script;
use File::Copy::Recursive qw(dircopy);
use File::Path            qw(mkpath rmtree);

use Less::Config qw(config);

my $ga_id     = config()->{google_analytics_id};
my $repo_url  = 'https://github.com/Ovid/tramp-freighter.git';
my $clone_dir = 'tramp-freighter';
my $dest_dir  = 'paad/tramp-freighter';

# Clone or pull the tramp-freighter repo
if ( -d $clone_dir ) {
    say "Updating $clone_dir ...";
    system( 'git', '-C', $clone_dir, 'pull', '--quiet' ) == 0
      or die "git pull failed: $?";
}
else {
    say "Cloning $repo_url into $clone_dir ...";
    system( 'git', 'clone', '--quiet', $repo_url, $clone_dir ) == 0
      or die "git clone failed: $?";
}

# Build the Vite project
say "Installing npm dependencies ...";
system( 'npm', '--prefix', $clone_dir, 'install', '--silent' ) == 0
  or die "npm install failed: $?";

# "Enter the Matrix" shows the game's test coverage, but only when told that the
# report belongs to this code. So measure it here, straight before the build. A
# failing test stops the script while the published copy is still untouched.
say "Running the tests with coverage ...";
system( 'npm', '--prefix', $clone_dir, 'run', 'test:coverage', '--', '--run' ) == 0
  or die "npm run test:coverage failed: $?";

say "Building Vite project ...";
local $ENV{VITE_BASE_PATH}    = "/$dest_dir/";
local $ENV{CODE_MAP_COVERAGE} = 1;
system( 'npm', '--prefix', $clone_dir, 'run', 'build' ) == 0
  or die "npm run build failed: $?";

# Clean and recreate destination
if ( -d $dest_dir ) {
    say "Cleaning $dest_dir ...";
    rmtree($dest_dir);
}
mkpath($dest_dir);

# Copy built files from dist/
my $dist_dir = "$clone_dir/dist";
die "Build output directory $dist_dir does not exist\n" unless -d $dist_dir;

dircopy( $dist_dir, $dest_dir )
  or die "Failed to copy $dist_dir to $dest_dir: $!";
say "  Copied dist/ to $dest_dir/";

# Inject Google Analytics tag into index.html
my $index = "$dest_dir/index.html";
my $html  = slurp($index);
my $gtag  = <<"GTAG";
<!-- Google tag (gtag.js) -->
<script async src="https://www.googletagmanager.com/gtag/js?id=$ga_id"></script>
<script>
  window.dataLayer = window.dataLayer || [];
  function gtag(){dataLayer.push(arguments);}
  gtag('js', new Date());
  gtag('config', '$ga_id');
</script>
GTAG

# The game's own policy lets the page contact only its own site, which would
# stop Analytics from reporting visits. The tag's inline script is not covered:
# it runs only because it goes in above the policy.
my $ga_policy = join ' ',
  "script-src 'self' https://*.googletagmanager.com;",
  "img-src 'self' https://*.google-analytics.com https://*.googletagmanager.com;",
  "connect-src 'self' https://*.google-analytics.com https://*.analytics.google.com https://*.googletagmanager.com;";
if ( $html =~ s{(http-equiv="Content-Security-Policy" content="default-src 'self';)}{$1 $ga_policy} ) {
    say "  Allowed Google Analytics in the security policy";
}
else {
    warn "Could not find the security policy in $index; check that analytics still works\n";
}

if ( $html =~ s{(<head[^>]*>)}{$1\n$gtag} ) {
    splat( $index, $html );
    say "  Injected Google Analytics tag";
}
else {
    warn "Could not find <head> tag in $index to inject analytics\n";
}

say "Done. Tramp Freighter site deployed to $dest_dir/";
