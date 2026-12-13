#!/usr/bin/env perl
#
# isbnx.pl 
#       [--parallel NUMBER_OF_PROCESSES] 
#       [--sleep SECONDS_TO_WAIT] 
#       [--write] 
#       [--copy] 
#       [--move] 
#       [--rename] 
#       [--completed-dir <target-dir>] 
#       [--failed-dir <target-dir>] 
#       <filename> [filename2 [...]] 
#
#
# This Perl script takes a set of ebook files as input and tries to extract 
# the ISBN number from each file. If successful, the ISBN number is shown for
# each file. In addition, the script also allows the following further actions:
#  --parallel to allow the execution of up to  N parallel jobs
#  --sleep to add waiting time (in seconds) before fetching the online meta data
#  --write new meta data into the book file based on online sources and by using the ISBN
#  --copy successfully and unsuccessfully resolved book files into different target folders
#  --move successfully and unsuccessfully resolved book files into different target folders
#  --rename successfully resolved file in-place 
#
# The target folders can be specified via --completed-dir and --failed-dir. 
# If --copy or --move is used, the ISBN-13 identifier is used as filename.
# Existing files are never overwritten: if the target name is taken, a
# "_dup<N>" suffix is added (e.g. 978-3-16-148410-0_dup1.pdf).
#
# It is recommended to disable parallelism and set the sleep parameter to 
# prevent rate limiting penalties when using this script with large batches of
# book files if also online meta data fetching (--write) is enabled. 
#

use strict;
use warnings;
use feature 'say';

use Parallel::ForkManager;
use Getopt::Long;
use POSIX;
use File::Copy;
use File::Path qw(make_path);
use File::Temp qw(tempfile);
use File::Spec::Functions qw(catfile);
use File::Basename;
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use Cwd qw(abs_path);
use File::Slurp;

use List::Util qw(max);
use Sys::Info;
use Business::ISBN;

use Data::Dumper qw(Dumper);

# Prints the usage text and exits. Exit code 0 goes to STDOUT (--help),
# any other exit code goes to STDERR (wrong usage).
sub _usage{
    my ($exitcode) = @_;
    my $fh = $exitcode ? \*STDERR : \*STDOUT;
    print $fh <<"USAGE";
Usage: $0 [OPTIONS] <file> [file2 [...]]

Extracts the ISBN-13 from PDF/EPUB files and prints "[ISBN] file" per file.

Options:
  --parallel N           Run up to N parallel jobs (default: CPU cores - 1)
  --sleep SECONDS        Wait before fetching online metadata (default: 0)
  --write                Write online-fetched metadata into resolved files
  --copy                 Copy files into --completed-dir / --failed-dir
  --move                 Move files into --completed-dir / --failed-dir
  --rename               Rename resolved files in place to their ISBN-13
  --completed-dir DIR    Target folder for resolved files (default: _WITH_ISBN)
  --failed-dir DIR       Target folder for unresolved files (default: _WITHOUT_ISBN)
  -h, --help             Show this help and exit

--copy, --move and --rename cannot be combined. Existing files are never
overwritten: duplicates get a "_dup<N>" suffix.
USAGE
    exit $exitcode;
}


my $targetDirWithoutISBN = "_WITHOUT_ISBN";
my $targetDirWithISBN = "_WITH_ISBN";
my $parallel = max((Sys::Info->new->device( CPU => my %options )->count || 1) -1, 1); #use N-1 cores, minimum 1 times multiplier (4)
my $moveflag = '';
my $copyflag = '';
my $renameflag = '';
my $sleep = 0;
my $writemetadataflag = '';
my $helpflag = '';
GetOptions ('parallel=i' => \$parallel,
            'completed-dir=s' => \$targetDirWithISBN,
            'failed-dir=s' => \$targetDirWithoutISBN,
            'sleep=i' => \$sleep,
            'move' => \$moveflag,
            'copy' => \$copyflag,
            'rename' => \$renameflag,
            'write' => \$writemetadataflag,
            'help|h' => \$helpflag) or _usage(2);

_usage(0) if $helpflag;
_usage(2) unless @ARGV;

if($copyflag && $moveflag){
    die("Cannot combine copy and move flag");
}elsif($copyflag && $renameflag){
    die("Cannot combine copy and inplace flag");
}elsif($moveflag && $renameflag){
    die("Cannot combine move and inplace flag");
}elsif($copyflag || $moveflag){
    unless (-d "$targetDirWithISBN"){ 
        make_path($targetDirWithISBN) or die "Error while creating the directory for completed PDFs: $!"; 
    }
    unless (-d "$targetDirWithoutISBN"){ 
        make_path($targetDirWithoutISBN) or die "Error while creating the directory for failed PDFs: $!"; 
    }
}


my $manager = Parallel::ForkManager->new($parallel);    

Books: foreach my $file (@ARGV) {
    unless (-f $file && -r _) {
        warn "Skipping '$file': not a readable file.\n";
        next Books;
    }
    unless ($file =~ /\.pdf$/i || $file =~ /\.epub$/i) {
        warn "Skipping '$file': has not a support file format.\n";
        next Books;
    }
    $manager->start and next Books;
    # Case-insensitive, so that "BOOK.PDF" yields ext ".PDF" and not an empty ext.
    my ($name, $dir, $ext) = fileparse($file, qr/\.(?i:pdf|epub)/);
    my ($isbn) = _extract_isbn($file, $ext);
    if($isbn){
        say "[$isbn] ".$file;
        if($writemetadataflag){
            sleep($sleep);
            if(_update_meta_data($file, $ext, $isbn)){

            }
            else{
                warn "Error while updating meta data of $file.";
            }
        }
        if($moveflag){
            _transfer('move', $file, $targetDirWithISBN, $isbn, $ext);
        }elsif($copyflag){
            _transfer('copy', $file, $targetDirWithISBN, $isbn, $ext);
        }elsif($renameflag){
            _transfer('move', $file, dirname($file), $isbn, $ext);
        }
    } else {
        say "[???-?-?????-???-?] ".$file;
        if($moveflag){
            _transfer('move', $file, $targetDirWithoutISBN, $name, $ext);
        }elsif($copyflag){
            _transfer('copy', $file, $targetDirWithoutISBN, $name, $ext);
        }

    }
    $manager->finish;
}
$manager->wait_all_children;


sub _extract_isbn{
    my ($file,$ext) = @_;
	my $regex1=qr/(?:ISBN\-13|ISBN13|ISBN\-10|ISBN10|ISBN|isbn).*?\n*?.*?(?<isbn>[0-9\-\.–­―—\^ ]{9,28}[0-9xX])/;
	my $regex2=qr/(?<isbn>[0-9\-\.–­―—\^ ]{9,28}[0-9xX])/;
	my $ex_isbn;

    my $booktext  = '';
    my $arg = _safe_path($file);
    if($ext =~ /\.pdf$/i){
        my ($pfh, $ptxt) = tempfile(SUFFIX => ".txt");
        # Exit code is ignored on purpose: pdftotext can fail on a later
        # page and still have written usable text for the first pages.
        _run(undef, 'pdftotext', '-f', 1, '-l', 16, $arg, $ptxt);
        $booktext = read_file($ptxt) if -s $ptxt;
        unlink "$ptxt" or warn "Could not unlink $ptxt: $!";
    } elsif($ext =~ /\.epub$/i){
        my ($tfh, $tmpfile) = tempfile(SUFFIX => ".txt");        
        if(_run(undef, 'ebook-convert', $arg, $tmpfile) == 0){
            $booktext = read_file($tmpfile);
            unlink "$tmpfile" or warn "Could not unlink $tmpfile: $!";            
        }else{
            unlink "$tmpfile" or warn "Could not unlink $tmpfile: $!";            
            return 0;
        }
    }

    for my $regex ($regex1, $regex2){
        while ($booktext=~ m/$regex/g)
        {	
            my $extracted_isbn = _verify_isbn($+{isbn});
            if ($extracted_isbn) { 
                return $extracted_isbn; 
            }			
        }
    }
    return 0;
}

sub _verify_isbn{
    my ($i) = @_;
	$i =~ s/[^0-9xX]//g;
	if (length($i) < 10) 
	{ 
		return 0;
	}
	if (length($i) > 10 && length($i) < 13)
	{
		$i = substr($i, 0, 10);
	}
	elsif (length($i) > 13)
	{
		$i = substr($i, 0, 13);
	}

    my $icheck = Business::ISBN->new($i) or return 0;
	unless ($icheck->is_valid || $icheck->error == -3) { 
		return 0;
	};
    return $icheck->as_isbn13->as_string;
}

sub _update_meta_data{
    my($file, $ext, $isbn) = @_;
    my ($tfh, $tmpfile) = tempfile();
    #say $tmpfile;

    if(_run($tmpfile, 'fetch-ebook-metadata', "--isbn=$isbn", '--opf') == 0){
        _run(undef, 'ebook-meta', _safe_path($file), '--isbn', $isbn, '--from-opf', $tmpfile);
		unlink "$tmpfile" or warn "Could not unlink $tmpfile: $!";
        return 1;        
    } else {
		unlink "$tmpfile" or warn "Could not unlink $tmpfile: $!";
        return 0;
    }
}

# Reserves a free target path in $dir by creating an empty file there.
# Tries "$base$ext" first, then "${base}_dup1$ext", "${base}_dup2$ext", ...
# O_EXCL makes the reservation atomic, so parallel workers that resolve
# the same ISBN cannot pick the same name.
sub _reserve_target{
    my ($dir, $base, $ext) = @_;
    for(my $n = 0; ; $n++){
        my $candidate = catfile($dir, $n ? "${base}_dup$n$ext" : "$base$ext");
        if(sysopen(my $fh, $candidate, O_WRONLY|O_CREAT|O_EXCL)){
            close $fh;
            return $candidate;
        }
        return undef unless $!{EEXIST};
    }
}

# Copies or moves $file to $dir as "$base$ext" without overwriting any
# existing file. Returns 1 on success, 0 on failure.
sub _transfer{
    my ($action, $file, $dir, $base, $ext) = @_;
    my $plain = catfile($dir, "$base$ext");

    # File already has its target name (e.g. --rename on a second run).
    if(-e $plain && abs_path($plain) eq abs_path($file)){
        return 1;
    }

    my $target = _reserve_target($dir, $base, $ext);
    unless(defined $target){
        warn "Could not create a target file for '$file' in '$dir': $!\n";
        return 0;
    }

    # Both copy and move replace the empty placeholder file.
    my $ok = $action eq 'copy' ? copy($file, $target) : move($file, $target);
    unless($ok){
        my $err = $!;
        unlink $target;
        warn "Could not $action '$file' to '$target': $err\n";
        return 0;
    }
    warn "Target '$plain' exists, used '$target' for '$file'.\n" if $target ne $plain;
    return 1;
}

# Runs @cmd directly, without a shell, so file names are passed to the
# program unchanged and are never expanded or executed.
# STDOUT goes to $out (or /dev/null if undef), STDERR goes to /dev/null.
# Returns the exit status like system().
sub _run{
    my ($out, @cmd) = @_;
    my $pid = fork;
    return -1 unless defined $pid;
    if($pid == 0){
        open(STDOUT, '>', $out // '/dev/null') or exit 127;
        open(STDERR, '>', '/dev/null')         or exit 127;
        exec { $cmd[0] } @cmd;    # block form never uses a shell
        exit 127;
    }
    waitpid($pid, 0);
    return $?;
}

# Prefixes relative paths that start with "-" with "./", so that external
# tools do not read a file name such as "-o.pdf" as an option.
sub _safe_path{
    my ($file) = @_;
    return $file =~ m{^-} ? "./$file" : $file;
}
