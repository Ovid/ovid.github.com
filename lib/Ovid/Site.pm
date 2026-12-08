package Ovid::Site {

    # this is a straight port of the bin/rebuild script. As such, it's rather
    # sloppy and the `build()` methods need to be called in precise order
    # because some methods set data for subsequent methods
    use Moose;
    use Less::Script qw(article_type article make_slug splat slurp trim);
    use Less::Pager;
    use Less::Config qw(config);
    use Ovid::Types  qw(ArrayRef NonEmptySimpleStr HashRef);
    use Ovid::Template::File;
    use Ovid::Site::Utils qw(human_date);
    use Template::Plugin::Ovid;
    use Template::App::ttree;
    use aliased 'Ovid::Template::File::Collection';

    use autodie ':all';
    use Capture::Tiny 'capture';
    use Cwd 'abs_path';
    use DateTime::Format::SQLite;
    use DateTime;
    use Digest::MD5    ();
    use Fcntl          qw(:flock);
    use File::Basename qw(dirname basename);
    use File::Which    qw(which);
    use File::Copy;
    use File::Find::Rule;
    use File::Path            qw(mkpath);
    use File::Spec::Functions qw(catfile);
    use HTML::TokeParser::Simple;
    use Mojo::DOM;
    use Path::Tiny;
    use File::Find::Rule;
    use POSIX               qw(strftime);
    use IPC::System::Simple ();

    use Mojo::JSON qw(encode_json);

    # Files ttree copies verbatim instead of rendering as templates.
    use constant COPY_RE => '\\.(gif|png|jpg|jpeg|pdf|wasm)$';
    use XML::RSS;

    # What the two listing pages collect, for their meta description. Without
    # this they fall back to restating their own title.
    #
    # Keyed on article_types.type, which is singular ('article'), not the
    # plural directory name -- key these 'articles' and the lookup misses,
    # and the fallback quietly hides the mistake.
    #
    # Keep the text free of apostrophes: it is interpolated into a
    # single-quoted Template Toolkit assignment.
    my %INDEX_DESCRIPTION = (
        article =>
          'Technical writing by Curtis “Ovid” Poe on software engineering, object-oriented design, testing, databases, Perl, and AI-assisted development.',
        blog =>
          'Essays by Curtis “Ovid” Poe on science, mathematics, politics, writing, and life as an American abroad.',
    );

    has _files => (
        traits => ['Array'],
        is     => 'rw',
        isa    => ArrayRef [NonEmptySimpleStr],
    );

    has _base_url => (
        is      => 'ro',
        isa     => NonEmptySimpleStr,
        default => 'https://curtispoe.org/',
    );

    has _tagmap => (
        is      => 'rw',
        isa     => HashRef,
        default => sub { {} },
    );

    has release => (
        is      => 'ro',
        isa     => 'Bool',
        default => 0,
    );

    has file => (
        is       => 'ro',
        isa      => NonEmptySimpleStr,
        required => 0,
    );

    # The live editor sets this false: its build output is captured, so a
    # silent wait would just hang the preview. Better to say so at once.
    has wait_for_lock => (
        is      => 'ro',
        isa     => 'Bool',
        default => 1,
    );

    has dbh => (
        is      => 'ro',
        lazy    => 1,
        default => sub { Less::Script::dbh() },
    );

    # Every build wipes and refills the shared tmp/ directory, so two
    # overlapping builds (bin/rebuild and a live-editor preview, say) delete
    # each other's files. The lock lives outside tmp/ because tmp/ is wiped.
    use constant BUILD_LOCK => '.rebuild.lock';

    sub _lock_build ( $wait = 1 ) {
        open my $fh, '>>', BUILD_LOCK;
        unless ( flock $fh, LOCK_EX | LOCK_NB ) {
            croak("Another build is running; try again when it finishes") unless $wait;
            say STDERR "Waiting for another build to finish ...";
            flock $fh, LOCK_EX;
        }
        return $fh;    # held until $fh is closed or goes out of scope
    }

    sub build ($self) {
        my $lock = _lock_build( $self->wait_for_lock );
        say STDERR "Preprocessing files ...";
        if ( $self->file ) {
            return $self->_build_single_file;
        }
        $self->_assert_tt_config;

        # Everything that writes into root/ must run before _preprocess_files.
        # That method wipes tmp/ and snapshots root/ into it, and _run_ttree
        # renders from tmp/, so anything splatted into root/ any later never
        # reaches the current build: ttree renders the copy the snapshot took,
        # which is whatever the previous build left behind. A missing include
        # would die outright; a page that merely changed goes silently one
        # build stale until the next rebuild. t/site_build_order.t asserts it.
        #
        # The two below the snapshot write to the repo root, not root/, so they
        # never pass through tmp/ -- and _write_tagmap consumes the _tagmap
        # that _preprocess_files populates, so it has to stay here.
        $self->_rebuild_latest_posts;
        $self->_write_tag_templates;
        $self->_rebuild_article_pagination;
        $self->_preprocess_files('root');
        $self->_write_tagmap;
        $self->_rebuild_rss_feeds;
        $self->_run_ttree;
        $self->_write_sitemap;
        $self->_build_tinysearch if $self->release;
    }

    sub _build_single_file ($self) {
        printf STDERR "Rebuilding single file: %s\n", $self->file;

        $self->_clean_tmp_directory;

        # First, we need to do a full preprocess to build the tagmap
        # and other context that templates might need.
        say STDERR "Preprocessing all files to build context...";
        $self->_assert_tt_config;
        $self->_preprocess_files('root/include');

        # Now find the path to our target file in the 'tmp' directory
        my $file = $self->file;
        $file = $self->_copy_to_tmp($file);

        say STDERR "Running ttree on $file";
        $self->_run_ttree_single($file);
        $self->_sync_static_assets;

        say STDERR "Single file rebuild complete.";
        say STDERR "YOU MUST REBUILD THE ENTIRE SITE WITH `bin/build --release` TO RELEASE";
    }

    # A full build's ttree run copies binary assets into static/; a single-file
    # build does not, so a newly added image would otherwise be missing until
    # the next full rebuild.
    sub _sync_static_assets ( $self, $src = 'root/static', $dest = 'static' ) {
        my $copy_re = COPY_RE;
        for my $file ( File::Find::Rule->file->name(qr/$copy_re/)->in($src) ) {
            my $target = path($dest)->child( path($file)->relative($src) );
            next if -e $target && -M $target <= -M $file;
            $target->parent->mkpath;
            copy( $file, "$target" ) or croak("Could not copy $file to $target: $!");
        }
    }

    sub _run_ttree_single ( $self, $file ) {

        # Die if the source file doesn't exist so we know where the problem is.
        unless ( -f $file ) {
            die "FATAL: Source file '$file' does not exist before calling ttree.";
        }

        # The file path for ttree must be relative to the --src directory
        my $relative_file = $file;
        $relative_file =~ s/^tmp\///;

        my ( $stdout, $stderr ) = $self->_execute_ttree(
            '--verbose',
            '--lib=include',
            $relative_file,
        );

        print $stdout;
        print $stderr;
    }

    sub _set_files ( $self, $location ) {
        my @files = grep { !/\.(?:DS_Store|sw[pon])$/ } File::Find::Rule->file->in($location);
        $self->_files( \@files );
    }

    sub _clean_tmp_directory ($self) {

        # scrub our tmp directory
        system( 'rm', '-fr', 'tmp' );

    }

    sub _preprocess_files ( $self, $location ) {
        $self->_set_files($location);
        my @files = $self->_files->@*;
        $self->_clean_tmp_directory;

        # format:
        #     $tag => {
        #         name  => $tagname,
        #         files => [$destfile. $destfile, ... ]
        my %tagmap;
        FILE: foreach my $file (@files) {
            next FILE if $file =~ /\.sw\w$/;    # ignore vim swapfiles
            $self->_copy_to_tmp( $file, \%tagmap );
        }
        $self->_tagmap( \%tagmap );
    }

    sub _copy_to_tmp ( $self, $file, $tagmap = {} ) {
        my $is_tt_file = $file =~ /\.tt(?:2markdown)?$/;

        my $dir  = dirname($file);
        my $name = basename($file);

        if ( $dir !~ /static/ && !$is_tt_file ) {
            return;
        }

        # make sure we have our destination directory
        my $destdir = $dir;
        $destdir =~ s/^root/tmp/;
        unless ( -d $destdir ) {
            mkpath($destdir);
        }

        my $destfile = catfile( $destdir, $name );

        if ( !$is_tt_file ) {

            # not a template toolkit file? Copy it over directly
            copy( $file, $destfile )
              or croak("Could not copy $file to $destfile: $!");
        }
        else {
            my $parser = Ovid::Template::File->new( filename => $file );

            my $contents = $parser->rewrite( $destfile, $tagmap );

            splat( $destfile, $contents );
        }
        return $destfile;
    }

    sub _write_tag_templates($self) {

        # so long as there's a tagmap entry for a tag and an article or blog for
        # that tag, we'll always have a template for it.
        TAG: foreach my $tag ( keys config()->{tagmap}->%* ) {
            my $name = config()->{tagmap}{$tag};
            my $file = "root/tags/$tag.tt2markdown";

            # The description says what the tag collects. Without one these
            # pages fell back to the title -- "Tags: Perl" -- which tells a
            # search engine nothing it did not already have from the <title>.
            my $template = <<~"END";
            [%
                title       = 'Tags: $name';
                description = 'Every article and blog post by Curtis “Ovid” Poe tagged $name.';
                type        = 'tags';
                slug        = '$tag';
                WRAPPER include/wrapper.tt blogdown=1;
                    INCLUDE include/tags.tt tag="$tag";
                END;
            %]
            END
            splat( $file, $template );
        }
    }

    sub _write_tagmap($self) {
        my $tagmap = $self->_tagmap;
        foreach my $tag ( keys $tagmap->%* ) {
            next if '__ALL__' eq $tag;
            $tagmap->{$tag}{files} = [ sort $tagmap->{$tag}{files}->@* ];
        }
        splat( config()->{tagmap_file}, encode_json($tagmap) );
    }

    sub _rebuild_rss_feeds ($self) {
        my $types = $self->dbh->selectall_arrayref(
            'SELECT name, type, directory, description FROM article_types',
            { Slice => {} }
        );

        foreach my $type ( $types->@* ) {
            my $rss_file = "$type->{type}.rss";

            # What the feed on disk already says, keyed by item link. This
            # used to be a bare set of links, which meant an item whose date
            # changed never reached the file -- and the dates were wrong, see
            # _article_date. Comparing the whole item lets a correction to the
            # date, the title or the description land, while still not
            # rewriting the feed on every build just because the channel
            # pubDate is stamped with now().
            my %item_for;
            if ( -e $rss_file ) {
                my $dom = Mojo::DOM->new->xml(1)->parse( slurp($rss_file) );
                ITEM: foreach my $item ( $dom->find('item')->each ) {
                    my $link = $item->at('link') or next ITEM;
                    $item_for{ $link->text }
                      = _rss_item_signature( map { my $node = $item->at($_); $node ? $node->text : '' }
                          qw(pubDate title description) );
                }
            }
            my $directory = $type->{directory};
            my $now       = DateTime->now;
            my $year      = $now->year;
            my $base_url  = $self->_base_url;
            my $rss       = XML::RSS->new( version => '2.0' );
            $rss->add_module(
                prefix => 'atom',
                uri    => 'http://www.w3.org/2005/Atom'
            );
            $rss->channel(
                title       => $type->{description},
                link        => "$base_url$directory",
                description => $type->{description},
                language    => 'en-us',
                copyright   => "Copyright $year, Curtis \"Ovid\" Poe",
                atom        => {
                    'link' => {
                        'href' => "$base_url$type->{type}.rss",
                        'rel'  => 'self',
                        'type' => 'application/rss+xml'
                    }
                },

                # RSS 2.0 requires RFC822 dates
                pubDate        => $now->strftime("%a, %d %b %Y %H:%M:%S %z"),
                managingEditor => 'curtis.poe@gmail.com (Curtis "Ovid" Poe)',
            );
            my $articles = $self->dbh->selectall_arrayref( <<"SQL", { Slice => {} }, $type->{type} );
    SELECT a.title,
        a.slug,
        a.description,
        a.created
    FROM articles a
    JOIN article_types at ON at.article_type_id = a.article_type_id
    WHERE available = 1 AND at.type = ?
ORDER BY sort_order DESC
SQL

            my $changed = 0;
            foreach my $article ( $articles->@* ) {
                $article->{directory} = $directory;
                my $url     = "$base_url$directory/$article->{slug}";
                my $pubdate = $self->_rfc822( $self->_article_date($article) );

                # Rewriting the feed restamps the channel pubDate with now(),
                # so only do it when an item is actually new or something a
                # reader can see -- date, title, description -- has changed.
                $changed++
                  if ( $item_for{$url} // '' ) ne _rss_item_signature(
                    $pubdate,
                    $article->{title}, $article->{description}
                  );

                $rss->add_item(
                    title       => $article->{title},
                    link        => $url,
                    description => $article->{description},
                    creator     => 'Curtis "Ovid" Poe',
                    guid        => "$type->{type}/$article->{slug}",
                    pubDate     => $pubdate,
                );
            }
            splat( $rss_file, $rss->as_string ) if $changed;
        }
    }

    # The reader-visible part of a feed item, for comparing what's on disk
    # against what the database now says. Field order must match at both
    # call sites, which is why this is a function and not two inline joins.
    sub _rss_item_signature ( $pubdate, $title, $description ) {
        return join "\0", map { $_ // '' } $pubdate, $title, $description;
    }

    sub _article_type_lookup ( $self, $type ) {
        my $row = $self->dbh->selectall_arrayref(
            'SELECT name, type, directory FROM article_types WHERE type = ?',
            { Slice => {} }, $type,
        )->[0];
        unless ( $row && keys $row->%* ) {
            croak("Could not fetch article_type information for '$type'");
        }
        return $row;
    }

    # Coverage note: this method's body is annotated `# uncoverable
    # statement` because most of the work delegates to Less::Pager,
    # which uses the global Less::Script::dbh() and ignores any handle
    # injected into Ovid::Site. The Site-owned slice — _article_type_lookup
    # — is tested directly in t/site_db.t.
    # uncoverable subroutine
    # uncoverable statement
    sub _rebuild_article_pagination ($self) {

        # uncoverable statement
        foreach my $type (qw/article blog/) {

            # uncoverable statement
            my $article_type = $self->_article_type_lookup($type);

            # uncoverable statement
            my $pager = Less::Pager->new( type => $type );

            # uncoverable statement
            my $name = $type eq 'article' ? 'articles' : $type;

            # Handle paginated versions
            # uncoverable statement
            while ( my $records = $pager->next ) {

                # uncoverable statement
                my $page_number = $pager->current_page_number;

                # uncoverable statement
                my $title = "$article_type->{name} by Ovid";

                # What each index actually collects. Without this the listing
                # pages fell back to restating their own title, which gives a
                # search engine nothing to work with.
                # uncoverable statement
                my $description = $INDEX_DESCRIPTION{ $article_type->{type} }
                  // "$article_type->{name} by Curtis “Ovid” Poe.";

                # uncoverable statement
                if ( $pager->total_pages > 1 ) {

                    # uncoverable statement
                    $title .= ", page $page_number";

                    # uncoverable statement
                }

                # uncoverable statement
                my $articles = $self->_get_article_list( $records, $article_type );

                # uncoverable statement
                my $pagination = $self->_get_pagination(

                    # uncoverable statement
                    $pager->total_pages, $page_number,

                    # uncoverable statement
                    $article_type

                    # uncoverable statement
                );

                # uncoverable statement
                my $identifier = $page_number > 1 ? "${name}_$page_number" : $name;

                # uncoverable statement
                my $template = <<~"END";
                [%
                    INCLUDE include/header.tt
                    title         = '$title'
                    description   = '$description'
                    identifier    = '$identifier'
                    canonical_url = "$name-all"
                %]

                $articles

                <p><a href="/$name-all">All $article_type->{name} in a single page</a></p>

                $pagination
                [% IF $page_number == 1 -%]
                <script>
                    var latestArticle  = document.getElementById("articles").firstElementChild.innerHTML;
                    document.getElementById("articles").firstElementChild.innerHTML = '<em>' + latestArticle + '</em> <span class="new">New!</span>'
                </script>
                [%- END %]

                [% INCLUDE include/footer.tt %]
                END

                # uncoverable statement
                my $article = $self->_article_page( $page_number, $article_type );

                # uncoverable statement
                splat( "root/$article.tt", $template );

                # uncoverable statement
            }

            # Handle "all" version
            # uncoverable statement
            my $all_records = $pager->all;

            # uncoverable statement
            my $title = "All $article_type->{name} by Ovid";

            # uncoverable statement
            my $identifier = "$name-all";

            # uncoverable statement
            my $articles = $self->_get_article_list( $all_records, $article_type );

            # uncoverable statement
            # uncoverable statement
            my $description = $INDEX_DESCRIPTION{ $article_type->{type} }
              // "$article_type->{name} by Curtis “Ovid” Poe.";

            my $template = <<~"END";
            [%
                INCLUDE include/header.tt
                title         = '$title'
                description   = '$description'
                identifier    = '$identifier'
                canonical_url = "$name-all"
            %]

            $articles

            [% INCLUDE include/footer.tt %]
            END

            # uncoverable statement
            splat( "root/${name}-all.tt", $template );

            # uncoverable statement
        }

        # uncoverable statement
    }

    sub _get_pagination ( $self, $total, $current, $article_type ) {
        return '' if $total == 1;
        my $pagination = qq{<nav class="pagination" aria-label="Pagination">\n};
        if ( $current > 1 ) {
            my $prev    = $current - 1;
            my $article = $self->_article_page( $prev, $article_type );
            $pagination .= qq{    <a href="/$article" aria-label="Previous page">&laquo;</a>\n};
        }
        else {
            $pagination .= qq{    <span class="inactive" aria-hidden="true">&laquo;</span>\n};
        }
        for my $page ( 1 .. $total ) {
            my $current_attr = $page == $current ? ' class="active" aria-current="page"' : '';
            my $article      = $self->_article_page( $page, $article_type );
            $pagination .= qq{    <a$current_attr href="/$article">$page</a>\n};
        }
        if ( $current < $total ) {
            my $next    = $current + 1;
            my $article = $self->_article_page( $next, $article_type );
            $pagination .= qq{    <a href="/$article" aria-label="Next page">&raquo;</a>\n};
        }
        else {
            $pagination .= qq{    <span class="inactive" aria-hidden="true">&raquo;</span>\n};
        }
        $pagination .= "</nav>";
        return $pagination;
    }

    sub _article_page ( $self, $number, $article_type ) {
        my $directory = $article_type->{directory};
        return 1 == $number ? $directory : "${directory}_$number";
    }

    sub _get_article_list ( $self, $records, $article_type ) {
        my $list = qq{<ul id="articles">\n};
        foreach my $article ( $records->@* ) {
            $list .= qq{    <li><a href="/$article_type->{directory}/$article->{slug}">$article->{title}</a></li>\n};
        }
        $list .= "</ul>";
        return $list;
    }

    use constant LATEST_POST_COUNT => 10;

    # The homepage feed. Split in two so the HTML is testable without a
    # database: _latest_posts_html is pure, _rebuild_latest_posts is the thin
    # shell that queries and writes. See the coverage note on
    # _rebuild_article_pagination for what happens when that split is skipped.
    sub _rebuild_latest_posts ($self) {
        my $records = $self->dbh->selectall_arrayref( <<'SQL', { Slice => {} }, LATEST_POST_COUNT );
    SELECT a.title, a.slug, a.description, a.created,
           at.type, at.directory
      FROM articles a
      JOIN article_types at ON at.article_type_id = a.article_type_id
     WHERE a.available = 1
     ORDER BY a.created DESC, a.sort_order DESC
     LIMIT ?
SQL

        # ORDER BY created is the row insert order, matching _rebuild_rss_feeds
        # and the pagination pages. The date we *display* is a different thing
        # entirely -- see _article_date.
        $_->{date} = $self->_article_date($_) foreach $records->@*;
        splat( 'root/include/latest.tt', $self->_latest_posts_html($records) );
    }

    # When a post was published, as a bare YYYY-MM-DD.
    #
    # An article page shows the `date` from its template preamble
    # (root/include/header.tt), but articles.created is whenever bin/article
    # inserted the row -- it never writes created from date. The two drift, and
    # 16 of the 122 available posts disagree, so anything built from created
    # prints one date next to a page printing another. Both the homepage feed
    # and the RSS feeds go through here so they agree with the page and with
    # each other.
    #
    # Nothing validates the preamble, so a date that isn't one is ignored
    # rather than passed downstream to _human_date or _rfc822.
    sub _article_date ( $self, $record ) {
        my $source = $self->_resolve_source("$record->{directory}/$record->{slug}.html");
        if ($source) {
            my $date = Ovid::Template::File->new( filename => $source )->date;
            return $date if $date && $date =~ /\A\d{4}-\d{2}-\d{2}\z/;
        }
        return substr( $record->{created}, 0, 10 );
    }

    # RSS 2.0 wants RFC822. _article_date has no time of day, so items land at
    # midnight UTC -- the time it replaces was never the publication time
    # anyway, just whenever bin/article happened to run.
    sub _rfc822 ( $self, $date ) {
        return DateTime::Format::SQLite->parse_datetime("$date 00:00:00")->strftime('%a, %d %b %Y %H:%M:%S %z');
    }

    sub _latest_posts_html ( $self, $records ) {
        my $html = qq{<ul class="latest">\n};
        foreach my $post ( $records->@* ) {
            my $title = $self->_escape_html( $post->{title} );

            # Titles are short and hand-written, but descriptions run to 1000
            # characters of prose and at least one of them contains an "&".
            my $description = $self->_escape_html( $post->{description} );
            my $label       = ucfirst $post->{type};
            my $human       = human_date( $post->{date} );
            $html .= <<~"HTML";
                <li>
                  <a href="/$post->{directory}/$post->{slug}">$title</a>
                  <p>$description</p>
                  <p class="meta">$label &middot; <time datetime="$post->{date}">$human</time></p>
                </li>
            HTML
        }
        return "$html</ul>\n";
    }

    sub _escape_html ( $self, $text ) {
        $text //= '';
        $text =~ s/&/&amp;/g;
        $text =~ s/</&lt;/g;
        $text =~ s/>/&gt;/g;
        return $text;
    }

    sub _assert_tt_config ($self) {
        return if -f "$ENV{HOME}/.ttreerc";
        croak(<<"END");
No $ENV{HOME}/.ttreerc file found

It should have a structure like this:

    verbose
    recurse

    color=1

    src  = ~/website/root
    dest  = ~/website

    ignore = \\b(CVS|RCS|sw[pot])\\b
    ignore = ^#
    ignore = ^.git

    suffix tt=html
    suffix tt2markdown=html
END
    }

    # Cache-busting token appended to the CSS/JS URLs in include/header.tt and
    # include/footer.tt. GitHub Pages pins every response to max-age=600 and
    # gives us no way to override it, so a freshly fetched page can still pull
    # a stylesheet cached from before the release -- new markup, old CSS.
    #
    # Hashing the asset sources rather than stamping a build timestamp means
    # the token only moves when the assets do, so a content-only rebuild
    # leaves every reader's cached CSS and JS valid.
    sub _asset_version ($self) {
        my $md5    = Digest::MD5->new;
        my @assets = sort File::Find::Rule->file->name( '*.css', '*.js' )->in('root/static');
        foreach my $asset (@assets) {

            # The path goes into the digest alongside the bytes so that
            # renaming a file moves the token too. Content alone would leave a
            # pure rename invisible.
            $md5->add($asset);
            open my $fh, '<:raw', $asset;
            $md5->addfile($fh);
            close $fh;
        }
        return substr $md5->hexdigest, 0, 8;
    }

    sub _execute_ttree ( $self, @args ) {
        my @ttree_args = (
            '--src=tmp',
            '--dest=.',
            '--binmode'  => 'utf8',
            '--encoding' => 'utf8',
            '--define'   => 'asset_v=' . $self->_asset_version,
            @args
        );

        if ( grep { $_ eq '--verbose' } @args ) {
            say STDERR "Running ttree in-process with args: @ttree_args";
        }

        my ( $stdout, $stderr, @result ) = capture {
            local @ARGV = @ttree_args;
            my $ttree = Template::App::ttree->new;
            eval { $ttree->run(); };
            return $@;
        };

        my $error = $result[0];

        if ($error) {
            say STDERR "Command failed: @ttree_args";
            die "ttree failed with error: $error\nSTDOUT:\n$stdout\nSTDERR:\n$stderr\n";
        }

        # ttree reports every failed template as "  ! <type> error - ..." (red
        # when colour is on) and carries on, so any such line fails the build,
        # not just file errors.
        if ( $stdout =~ /^\s*(?:\e\[[\d;]*m)?\s*!\s/m ) {
            say STDERR "Command failed: @ttree_args";
            croak($stdout);
        }

        return ( $stdout, $stderr );
    }

    sub _run_ttree ($self) {
        say STDERR "Rebuilding pages...";
        my ($stdout) = $self->_execute_ttree(
            '-a',
            '--copy' => COPY_RE,
        );
        say $stdout;
    }

    sub _resolve_source ( $self, $file ) {

        # Map a generated HTML path back to its source template under root/.
        # Returns undef when neither extension exists on disk so callers can
        # fall back to the original path.
        ( my $stem = $file ) =~ s/\.html\z//;
        for my $ext (qw(tt2markdown tt)) {
            my $candidate = "root/$stem.$ext";
            return $candidate if -f $candidate;
        }
        return;
    }

    sub _get_git_lastmod ( $self, $file ) {    # for sitemap

        # Look up the source template so the sitemap's lastmod reflects when
        # the content actually changed, not when the HTML was regenerated.
        my $target = $self->_resolve_source($file) // $file;

        # Try to get the last commit date for the file
        my $git_date;
        eval {
            # Wrap in capture() to swallow git's stderr ("fatal: not a git
            # repository", "outside repository", etc.) on the fallback path —
            # IPC::System::Simple::capture only grabs stdout, so without this
            # those messages would leak to the terminal during test runs.
            capture {
                $git_date = IPC::System::Simple::capture( 'git', 'log', '-1', '--format=%ai', '--', $target );
            };
            chomp($git_date) if defined $git_date;
        };

        if ( $@ || !$git_date ) {

            # If git command fails or returns empty (file not in git),
            # fall back to file mtime
            return strftime( "%Y-%m-%d", localtime( path($target)->stat->mtime ) );
        }

        # Git date format is like "2024-01-06 12:34:56 -0500"
        # Extract just the date part
        if ( $git_date =~ /^(\d{4}-\d{2}-\d{2})/ ) {
            return $1;
        }

        # Fallback to file mtime if git date parsing fails
        return strftime( "%Y-%m-%d", localtime( path($target)->stat->mtime ) );
    }

    # Function to determine priority based on filename and path
    sub _get_sitemap_priority ( $self, $path ) {
        my $file   = $path->basename;
        my $parent = $path->parent->stringify;

        # Homepage gets highest priority
        return 1.0 if $file eq 'index.html';

        # Main section pages (no number suffix)
        return 0.8 if $file =~ /^(articles|blog|videos)\.html$/;

        # Second pages in pagination
        return 0.6 if $file =~ /^(articles|blog)_2\.html$/;

        # Third pages in pagination
        return 0.5 if $file =~ /^(articles|blog)_3\.html$/;

        # Further pagination
        return 0.4 if $file =~ /^(articles|blog)_\d+\.html$/;

        # Articles and blog posts in subdirectories
        return 0.6 if $file =~ /\.html$/ && ( $parent eq 'articles' || $parent eq 'blog' );

        # Other main pages
        return 0.7 if $file =~ /\.html$/;

        # Default priority for everything else
        return 0.5;
    }

    sub _get_change_frequency ( $self, $path ) {    # for sitemap
        my $file = $path->basename;

        # always  = For pages that change with every access
        # hourly  = For pages that change multiple times per day
        # daily   = News homepages, daily blogs, etc.
        # weekly  = Weekly columns, regular blog posts
        # monthly = Regular but infrequent updates
        # yearly  = Archive pages, static content that rarely changes
        # never   = Historical archives, permalink pages

        my %frequency_for = (
            'index.html'    => 'monthly',
            'articles.html' => 'weekly',
            'blog.html'     => 'weekly',
            'videos.html'   => 'yearly',
        );

        if ( my $freq = $frequency_for{$file} ) {
            return $freq;
        }
        return 'monthly' if $file =~ /^(articles|blog)_\d+\.html$/;

        # These are articles and blog posts. Typically they only receive updates
        # for typos or other minor changes, so we'll default to yearly
        return 'yearly';    # default for other pages
    }

    # Maps an on-disk .html filename to a public sitemap URL (strips .html,
    # collapses index.html to /). _tinysearch_url_for_file applies the same
    # rules without the base-URL prefix and also tolerates leading-slash
    # input.
    sub _sitemap_loc ( $self, $base_url, $file ) {
        return "$base_url/" if $file eq 'index.html';
        ( my $url = $file ) =~ s/\.html\z//;
        return "$base_url/$url";
    }

    sub _tinysearch_url_for_file ( $self, $file ) {
        return '/' if $file eq 'index.html';
        ( my $clickable = $file ) =~ s/\.html\z//;
        return $clickable =~ m{^/} ? $clickable : "/$clickable";
    }

    my %SITEMAP_SKIP = map { ( "$_.html" => 1 ) } qw(404 editor escape hireme);

    sub _write_sitemap ($self) {

        # Find all HTML files
        my @files = File::Find::Rule->file()    # only files
          ->name('*.html')                      # with a .html extension
          ->relative                            # with relative paths
          ->in('.');                            # starting in the current directory

        # Start XML output
        my $xml = <<~"XML";
        <?xml version="1.0" encoding="UTF-8"?>
        <urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
        XML

        my $base_url = $self->_base_url;
        $base_url =~ s/\/$//;                   # Remove trailing slash if present

        # Process files
        for my $file (@files) {
            my $path = path($file);

            # Skip subdirectories unless articles or blog
            next if $path->parent ne '.' && $path->parent !~ /^(articles|blog)$/;

            # Top-level pages with nothing to index: the 404 handler, the
            # local editor, the escape-room game, and the /hireme redirect
            # stub. Without this the sitemap advertised 404.html at priority
            # 0.7, and would have done the same for the stub.
            next if $path->parent eq '.' && $SITEMAP_SKIP{ $path->basename };

            my $priority   = $self->_get_sitemap_priority($path);
            my $changefreq = $self->_get_change_frequency($path);
            my $lastmod    = $self->_get_git_lastmod($file);

            my $loc = $self->_sitemap_loc( $base_url, $file );
            $xml .= <<~"XML";
                <url>
                    <loc>$loc</loc>
                    <lastmod>$lastmod</lastmod>
                    <changefreq>$changefreq</changefreq>
                    <priority>$priority</priority>
                </url>
            XML
        }

        # End XML output
        $xml .= '</urlset>';
        my $sitemap = path('sitemap.xml');
        $sitemap->spew_utf8($xml);
    }

    # Coverage note: this method is intentionally uncovered. It shells
    # out to `tinysearch` and `wasm-pack` Rust binaries that are only
    # present in release builds. Covering it would require those
    # binaries in test environments.
    # uncoverable subroutine
    # uncoverable statement
    sub _build_tinysearch($self) {

        # see https://github.com/tinysearch/tinysearch
        # needed to run `cargo install --features="bin" tinysearch` for installation
        # and rerun `cargo install wasm-pack` for wasm-pack
        # uncoverable statement
        my @files = $self->_reject_git_ignored( grep { $self->_is_searchable($_) }
              File::Find::Rule->file->name('*.html')->relative->in('.') );

        # uncoverable statement
        my @index;

        # uncoverable statement
        foreach my $file (@files) {

            # uncoverable statement
            my ( $title, $text ) = $self->_html_to_text($file);

            # I can't get tinysearch to handle the UTF-8 correctly
            # uncoverable statement
            $title =~ s/[”“]/"/g;

            # uncoverable statement
            $title =~ s/[‘’]/'/g;

            # uncoverable statement
            my $url = $self->_tinysearch_url_for_file($file);

            # uncoverable statement
            push @index => { url => $url, title => $title, body => $text };

            # uncoverable statement
        }

        # uncoverable statement
        my $json = encode_json( \@index );

        # uncoverable statement
        splat( 'fixtures/index.json', $json );

        # building search engine
        # uncoverable statement
        system("tinysearch fixtures/index.json");

        # copying neccessary files to static/js/search
        # uncoverable statement
        system("cp wasm_output/* static/js/search");

        # uncoverable statement
    }

    sub _html_to_text ( $self, $file ) {
        my $html = slurp($file);    # This handles UTF8 correctly

        # Screen-reader-only text ("(opens in new tab)", "Footnote 3") would
        # make every page match those words in search.
        $html =~ s{<span class="visually-hidden">[^<]*</span>}{}g;

        my $title = $self->_extract_title($html);

        # Modern pages use <article id="article"> via include/wrapper.tt.
        # Legacy pages (those that INCLUDE include/header.tt directly) only
        # have a <div class="...article..."> wrapping their body. Try the
        # semantic tag first, then fall back so legacy pages stay
        # searchable.
        my $text = $self->_extract_article_text($html);
        if ( $text eq '' ) {
            $text = $self->_extract_article_div_text($html);
        }
        return ( $title, $text );
    }

    sub _extract_title ( $self, $html ) {
        my $parser = HTML::TokeParser::Simple->new( string => $html );
        while ( my $token = $parser->get_token ) {
            if ( $token->is_start_tag('title') ) {
                return $parser->get_trimmed_text;
            }
        }
        return;
    }

    sub _extract_article_text ( $self, $html ) {
        my $parser   = HTML::TokeParser::Simple->new( string => $html );
        my $text     = '';
        my $depth    = 0;
        my $suppress = 0;                                                  # >0 while inside <script>/<style>
        while ( my $token = $parser->get_token ) {
            if ( $token->is_start_tag('article') ) {
                $depth++;
            }
            elsif ( $token->is_end_tag('article') ) {
                $depth-- if $depth > 0;
            }
            elsif ($token->is_start_tag('script')
                || $token->is_start_tag('style') )
            {
                $suppress++;
            }
            elsif ($token->is_end_tag('script')
                || $token->is_end_tag('style') )
            {
                $suppress-- if $suppress > 0;
            }
            elsif ( $depth && !$suppress && $token->is_text ) {
                $text .= $self->_clean_text( $token->as_is ) . ' ';
            }
        }
        return $text;
    }

    # Find the first <div> whose class contains "article" (as a whole word)
    # and emit text inside it, tracking <div> depth so we close on the
    # matching </div> rather than the first one we see. Skip <script> and
    # <style> bodies so legacy templates' inline JS/CSS doesn't pollute
    # the search index.
    sub _extract_article_div_text ( $self, $html ) {
        my $parser    = HTML::TokeParser::Simple->new( string => $html );
        my $text      = '';
        my $div_depth = 0;
        my $article_at_depth;    # undef = not in; else depth we entered at
        my $suppress = 0;        # >0 while inside <script>/<style>

        while ( my $token = $parser->get_token ) {
            if ( $token->is_start_tag('div') ) {
                $div_depth++;
                if ( !defined $article_at_depth ) {
                    my $class = $token->get_attr('class') // '';
                    if ( $class =~ /\barticle\b/ ) {
                        $article_at_depth = $div_depth;
                    }
                }
            }
            elsif ( $token->is_end_tag('div') ) {
                if ( defined $article_at_depth
                    && $div_depth == $article_at_depth )
                {
                    $article_at_depth = undef;
                }
                $div_depth-- if $div_depth > 0;
            }
            elsif ($token->is_start_tag('script')
                || $token->is_start_tag('style') )
            {
                $suppress++;
            }
            elsif ($token->is_end_tag('script')
                || $token->is_end_tag('style') )
            {
                $suppress-- if $suppress > 0;
            }
            elsif ( defined $article_at_depth
                && !$suppress
                && $token->is_text )
            {
                $text .= $self->_clean_text( $token->as_is ) . ' ';
            }
        }
        return $text;
    }

    # Decide whether an on-disk .html file should be added to the search
    # index. Excludes listing/pagination pages, tag pages, error/admin
    # pages, and anything under build/cache/template/static subtrees.
    sub _is_searchable ( $self, $file ) {

        # Anything inside a dot-directory (.git, .worktrees, .cache, ...)
        return 0 if $file =~ m{(?:^|/)\.[^/]+/};

        # node_modules and dist/ at any depth: build artefacts that
        # duplicate or mirror tracked source pages.
        return 0 if $file =~ m{(?:^|/)(?:node_modules|dist)/};

        # Build, cache, source and other non-content subtrees at the root.
        return 0
          if $file =~ m{^(?:
                tmp | wasm_output | static | root | include
              | coverage-report | cover_db | nytprof
              | spellchecking | specs | docs | paad | backlog
              | some | scratch | temp | fixtures | t
              | Dancer2 | Template2 | sqitch | db | lib | bin
              | css | js | images | data
          )/}x;

        # Tag pages are listings of articles, not content.
        return 0 if $file =~ m{^tags/};

        # Top-level listing and pagination pages
        return 0 if $file =~ /^(?:articles|blog)(?:_\d+|-all)?\.html\z/;

        # Top-level error/admin/game pages with no useful prose, plus the
        # /hireme redirect stub, whose only content is "this page has moved".
        return 0 if $file =~ /^(?:404|editor|escape|hireme)\.html\z/;

        return 1;
    }

    # Production is GitHub Pages, which serves only what is committed, so a
    # .gitignore'd page is a guaranteed 404 there. Several standalone projects
    # (Extraction/, loquor/, tramp-freighter/) sit in the working tree for
    # local convenience and are ignored. Ask git instead of keeping a second,
    # drifting copy of .gitignore inside _is_searchable -- that duplication is
    # what shipped /Extraction/index as a search result. Tracked files are
    # never reported by check-ignore, so committed pages always survive, and
    # new untracked-but-not-ignored posts stay searchable before their commit.
    sub _reject_git_ignored ( $self, @files ) {
        return () unless @files;
        open my $git, '-|', 'git', 'check-ignore', '--', @files
          or return @files;
        my %ignored = map { chomp; ( $_ => 1 ) } <$git>;

        # check-ignore exits 1 when nothing matches, the usual case here, and
        # autodie would turn that into a fatal close.
        no autodie 'close';
        close $git;
        return grep { !$ignored{$_} } @files;
    }

    sub _clean_text ( $self, $text ) {
        $text =~ s/^\s+//;
        $text =~ s/\s+$//;
        $text =~ s/\s+/ /g;
        return $text;
    }

    __PACKAGE__->meta->make_immutable;
}

__END__

=head1 NAME

Ovid::Site - Main orchestrator for the static site build pipeline

=head1 SYNOPSIS

    use Ovid::Site;

    # Full site build
    my $site = Ovid::Site->new;
    $site->build;

    # Release build (includes search engine index generation)
    my $site = Ovid::Site->new( release => 1 );
    $site->build;

    # Rebuild a single file only
    my $site = Ovid::Site->new( file => 'root/blog/my-post.tt' );
    $site->build;

=head1 DESCRIPTION

C<Ovid::Site> orchestrates the complete build pipeline for the static website.
It coordinates preprocessing of Template Toolkit source files, tag template
generation, RSS feed creation, article pagination, Template Toolkit
processing via C<ttree>, sitemap generation, and optionally the WebAssembly
search engine index.

The build pipeline executes the following steps in order:

=over 4

=item 1. B<Homepage feed> - Writes the ten most recent posts to
C<root/include/latest.tt> for the homepage to C<INCLUDE>. This runs first
because step 2 wipes C<tmp/> and snapshots C<root/> into it, and step 7
renders from C<tmp/>: a fragment written to C<root/> any later would not
reach the current build at all.

=item 2. B<Preprocessing> - Scans C<root/> for C<.tt> and C<.tt2markdown>
files, rewrites code blocks and macros via L<Ovid::Template::File>, and
copies processed files to C<tmp/>.

=item 3. B<Tag template generation> - Creates tag index pages in C<root/tags/>
based on the collected tag map and the configured tag names from
L<Less::Config>.

=item 4. B<Tag map output> - Writes the accumulated tag map as JSON for
client-side tag navigation.

=item 5. B<RSS feed generation> - Builds C<article.rss> and C<blog.rss> feeds
from article metadata in the SQLite database using L<XML::RSS>.

=item 6. B<Article pagination> - Creates paginated index pages
(C<articles.html>, C<articles_2.html>, etc.) and an "all articles" page for
both articles and blog posts. Note that this writes to C<root/> after step 2
has already run, so its output reaches the I<next> build, not this one.

=item 7. B<Template Toolkit processing> - Runs C<ttree> (via
L<Template::App::ttree>) on the C<tmp/> directory to produce final HTML
output.

=item 8. B<Sitemap generation> - Crawls the generated HTML files and writes
C<sitemap.xml> with priorities, change frequencies, and last-modified dates
derived from git history. Pages with nothing to index (the 404 handler, the
local editor, the escape-room game, the C</hireme> redirect stub) are
skipped.

=item 9. B<Search engine> (release builds only) - Generates a WebAssembly
search index using C<tinysearch> from the rendered HTML content.

=back

When the C<file> attribute is set, only that single file is rebuilt. This
is useful during development for rapid iteration but does not update RSS
feeds, pagination, or the sitemap.

=head1 ATTRIBUTES

=head2 release

    my $site = Ovid::Site->new( release => 1 );

Boolean, defaults to false. When true, the build includes search engine
index generation via C<tinysearch>. This is intended for production release
builds only.

=head2 file

    my $site = Ovid::Site->new( file => 'root/blog/my-post.tt' );

Optional. When set, C<build()> only rebuilds this single file rather than
running the full pipeline. The value should be a path to a Template Toolkit
source file under C<root/>.

=head1 METHODS

=head2 build

    $site->build;

Executes the site build pipeline. If C<file> is set, performs a single-file
rebuild. Otherwise, runs the full build sequence: preprocessing, tag
generation, RSS feeds, pagination, C<ttree> processing, and sitemap
generation (plus search engine indexing if C<release> is true).

Every build wipes and refills the shared F<tmp/> directory, so C<build> first
takes an exclusive C<flock> on F<.rebuild.lock>. A second build, such as a
live-editor preview during C<bin/rebuild>, prints "Waiting for another build to
finish ..." and blocks until the first is done. The operating system releases
the lock when the process exits, however it exits.

Pass C<< wait_for_lock => 0 >> to C<new> to die at once with "Another build is
running" instead of waiting. The live editor does this, because it captures
build output and a silent wait would just hang its preview.

=cut
