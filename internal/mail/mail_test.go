package mail

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/NBISweden/sda-bpctl/internal/config"
)

const resendNote = "you may already have received an ingestion completion email for this dataset"

func testConfig() *config.Config {
	return &config.Config{
		DatasetFolder:                "DATASET_ABC",
		DatasetID:                    "aa-Dataset-abc",
		UserID:                       "user-1234",
		MailUploader:                 "jane@example.com",
		MailUploaderName:             "Jane Doe",
		MailUploaderOrganizationName: "Example Org",
		MailAddress:                  "sender@example.com",
		MailSMTPHost:                 "smtp.invalid",
		MailSMTPPort:                 587,
	}
}

// setGlobals sets the package flags for one test and restores them after.
func setGlobals(t *testing.T, resend bool, saveDir string) {
	t.Helper()
	oldResend, oldSave, oldDryRun, oldData := Resend, SaveRenderedDirectory, dryRun, DataDirectory
	Resend, SaveRenderedDirectory = resend, saveDir
	t.Cleanup(func() {
		Resend, SaveRenderedDirectory, dryRun, DataDirectory = oldResend, oldSave, oldDryRun, oldData
	})
}

func TestTemplatesResendNote(t *testing.T) {
	for _, tmpl := range []string{"notify-bigpicture.html", "notify-rems.html", "notify-submitter.html"} {
		for _, resend := range []bool{false, true} {
			data := TemplateData{Uploader: "Jane Doe", DatasetID: "aa-Dataset-abc", DatasetFolder: "DATASET_ABC", Resend: resend}
			body, err := renderTemplate(tmpl, data)
			if err != nil {
				t.Fatalf("%s: render failed: %v", tmpl, err)
			}
			if got := strings.Contains(body, resendNote); got != resend {
				t.Errorf("%s with Resend=%v: note present = %v", tmpl, resend, got)
			}
			if !strings.Contains(body, "aa-Dataset-abc") {
				t.Errorf("%s: dataset id missing from body", tmpl)
			}
			// the note sits before the signature
			if resend && strings.Index(body, resendNote) > strings.Index(body, "Best regards") {
				t.Errorf("%s: note is after the signature", tmpl)
			}
		}
	}
}

func TestNewResendSubjects(t *testing.T) {
	setGlobals(t, false, "")
	plain := New(testConfig())

	setGlobals(t, true, "")
	resent := New(testConfig())

	if len(plain.lookup) != 3 || len(resent.lookup) != 3 {
		t.Fatalf("expected 3 notifiers, got %d and %d", len(plain.lookup), len(resent.lookup))
	}
	for name, n := range plain.lookup {
		r := resent.lookup[name]
		if strings.HasPrefix(n.subject, resendSubjectPrefix) {
			t.Errorf("%s: subject %q has the resend prefix without --resend", name, n.subject)
		}
		if r.subject != resendSubjectPrefix+n.subject {
			t.Errorf("%s: resend subject %q, want %q", name, r.subject, resendSubjectPrefix+n.subject)
		}
		if r.email != n.email {
			t.Errorf("%s: receiver changed with --resend: %q vs %q", name, r.email, n.email)
		}
	}
	if !resent.data.Resend || plain.data.Resend {
		t.Errorf("template data Resend: plain=%v resent=%v", plain.data.Resend, resent.data.Resend)
	}
}

// A dry run with --save-rendered writes the three rendered mails and checks the
// attachments, but needs no SMTP server.
func TestDryRunSaveRendered(t *testing.T) {
	tmp := t.TempDir()
	dataDir := filepath.Join(tmp, "data")
	if err := os.MkdirAll(filepath.Join(dataDir, "xml"), 0o750); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{"xml/dataset.txt", "xml/rems.txt", "xml/policy.txt", "DATASET_ABC-stableIDs.txt"} {
		if err := os.WriteFile(filepath.Join(dataDir, f), []byte("content\n"), 0o640); err != nil {
			t.Fatal(err)
		}
	}
	saveDir := filepath.Join(tmp, "rendered")
	setGlobals(t, true, saveDir)
	DataDirectory = dataDir
	dryRun = true

	if err := Run(testConfig()); err != nil {
		t.Fatalf("dry run failed: %v", err)
	}
	for _, name := range []string{"BigPicture", "REMS", "Submitter"} {
		b, err := os.ReadFile(filepath.Join(saveDir, name+".html"))
		if err != nil {
			t.Fatalf("rendered mail for %s not written: %v", name, err)
		}
		s := string(b)
		if !strings.Contains(s, "Subject: "+resendSubjectPrefix) || !strings.Contains(s, resendNote) {
			t.Errorf("%s: rendered mail lacks the resend subject or note", name)
		}
	}
}

func TestDryRunMissingAttachment(t *testing.T) {
	setGlobals(t, true, "")
	DataDirectory = t.TempDir()
	dryRun = true
	if err := Run(testConfig()); err == nil || !strings.Contains(err.Error(), "does not exist") {
		t.Fatalf("expected a missing attachment error, got %v", err)
	}
}

func TestSelectedRecipients(t *testing.T) {
	got, err := selectedRecipients(nil)
	if err != nil || strings.Join(got, ",") != "BigPicture,REMS,Submitter" {
		t.Fatalf("default: got %v, %v", got, err)
	}
	got, err = selectedRecipients([]string{"Submitter", "REMS"})
	if err != nil || strings.Join(got, ",") != "REMS,Submitter" {
		t.Fatalf("subset keeps the fixed order: got %v, %v", got, err)
	}
	if _, err := selectedRecipients([]string{"rems"}); err == nil {
		t.Fatal("expected an error for an unknown recipient name")
	}
}
