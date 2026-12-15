package mail

import (
	"bytes"
	"embed"
	"fmt"
	"html/template"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/NBISweden/sda-bpctl/cmd"
	"github.com/NBISweden/sda-bpctl/internal/config"
	"github.com/spf13/cobra"
	gomail "github.com/wneessen/go-mail"
)

//go:embed templates/*.html
var templateFS embed.FS
var dryRun bool
var configPath string
var DataDirectory string

// Resend marks the mails as a corrected re-send of an earlier ingestion
// notification: the subjects get resendSubjectPrefix and the templates add a
// note that this mail replaces the earlier one.
var Resend bool

// SaveRenderedDirectory, when set, is where each rendered mail body is written
// (<notifier>.html), so the mails can be read before they are sent.
var SaveRenderedDirectory string

const resendSubjectPrefix = "Updated: "

// allRecipients are the notifications in the order they are sent.
var allRecipients = []string{"BigPicture", "REMS", "Submitter"}

// Recipients limits which notifications are sent, e.g. to finish a run that
// failed after the first mails went out. Empty means all of them.
var Recipients []string

var mailCmd = &cobra.Command{
	Use:   "mail",
	Short: "Send mail notifications",
	Long:  "Send mail notifications",
	RunE: func(cmd *cobra.Command, args []string) error {
		cfg, err := config.NewConfig(configPath)
		if err != nil {
			return err
		}
		err = Run(cfg)
		if err != nil {
			return err
		}
		return nil
	},
}

func init() {
	cmd.AddCommand(mailCmd)
	mailCmd.Flags().BoolVar(&dryRun, "dry-run", false, "Toggles dry-run mode. Dry run renders all mails and checks their attachments, but does not send them")
	mailCmd.Flags().StringVarP(&configPath, "config", "c", "config.yaml", "Path to configuration file")
	mailCmd.Flags().StringVarP(&DataDirectory, "data-directory", "d", "data", "Directory to retrieve files from to attach in mail notifications")
	mailCmd.Flags().BoolVar(&Resend, "resend", false, "Re-send the notifications of a dataset that was fixed after an earlier notification: adds a note that this mail replaces the earlier one and prefixes the subjects with \""+resendSubjectPrefix+"\"")
	mailCmd.Flags().StringVar(&SaveRenderedDirectory, "save-rendered", "", "Write each rendered mail body to <dir>/<recipient>.html (also in dry-run mode)")
	mailCmd.Flags().StringSliceVar(&Recipients, "recipients", nil, "Only send these notifications, comma separated: "+strings.Join(allRecipients, ",")+" (default: all)")
}

func Run(cfg *config.Config) error {
	recipients, err := selectedRecipients(Recipients)
	if err != nil {
		return err
	}
	m := New(cfg)
	for _, recipient := range recipients {
		if err := m.Notify(recipient, dryRun); err != nil {
			return fmt.Errorf("failed to notify %s: %w", recipient, err)
		}
	}
	return nil
}

// selectedRecipients returns the notifications to send, in the fixed order,
// checking that every requested name is known.
func selectedRecipients(requested []string) ([]string, error) {
	if len(requested) == 0 {
		return allRecipients, nil
	}
	for _, r := range requested {
		if !slices.Contains(allRecipients, r) {
			return nil, fmt.Errorf("unknown recipient %q, use one of %s", r, strings.Join(allRecipients, ","))
		}
	}
	var out []string
	for _, r := range allRecipients {
		if slices.Contains(requested, r) {
			out = append(out, r)
		}
	}
	return out, nil
}

type Mail struct {
	smtpHost string
	smtpPort int
	email    string
	password string
	from     string
	data     TemplateData
	lookup   map[string]Notifiers
}

type TemplateData struct {
	Uploader         string
	OrganizationName string
	DatasetID        string
	DatasetFolder    string
	Resend           bool
}

type Notifiers struct {
	email       string
	cc          []string
	template    string
	subject     string
	attachments []string
}

func New(c *config.Config) *Mail {
	m := &Mail{
		smtpHost: c.MailSMTPHost,
		smtpPort: c.MailSMTPPort,
		email:    c.MailAddress,
		password: c.MailPassword,
		from:     c.MailAddress,
		data: TemplateData{
			Uploader:         c.MailUploaderName,
			OrganizationName: c.MailUploaderOrganizationName,
			DatasetID:        c.DatasetID,
			DatasetFolder:    c.DatasetFolder,
			Resend:           Resend,
		},
		lookup: map[string]Notifiers{
			"Submitter": {
				email:       c.MailUploader,
				template:    "notify-submitter.html",
				subject:     "Successful Ingestion of Your Dataset Submission",
				attachments: []string{fmt.Sprintf("%s/%s-stableIDs.txt", DataDirectory, c.DatasetFolder)},
			},
			"BigPicture": {
				email:       "submit@bigpicture.eu",
				template:    "notify-bigpicture.html",
				subject:     fmt.Sprintf("Dataset %s has been ingested", c.DatasetID),
				attachments: []string{fmt.Sprintf("%s/xml/dataset.txt", DataDirectory), fmt.Sprintf("%s/xml/policy.txt", DataDirectory)},
			},
			"REMS": {
				email:       "jarno.laitinen@csc.fi",
				template:    "notify-rems.html",
				subject:     fmt.Sprintf("Dataset %s has been ingested", c.DatasetID),
				attachments: []string{fmt.Sprintf("%s/xml/dataset.txt", DataDirectory), fmt.Sprintf("%s/xml/rems.txt", DataDirectory), fmt.Sprintf("%s/xml/policy.txt", DataDirectory)},
			},
		},
	}
	if Resend {
		for name, n := range m.lookup {
			n.subject = resendSubjectPrefix + n.subject
			m.lookup[name] = n
		}
	}
	return m
}

func (mail *Mail) Notify(notifier string, dryRun bool) error {
	htmlBody, err := renderTemplate(mail.lookup[notifier].template, mail.data)
	if err != nil {
		return fmt.Errorf("failed to render mail template: %v", err)
	}

	if SaveRenderedDirectory != "" {
		if err := saveRendered(SaveRenderedDirectory, notifier, mail.lookup[notifier], htmlBody); err != nil {
			return err
		}
	}

	err = mail.send(mail.lookup[notifier].subject, htmlBody, mail.lookup[notifier].email, mail.lookup[notifier].attachments, mail.lookup[notifier].cc)
	if err != nil {
		return fmt.Errorf("failed to send mail notification %v", err)
	}

	return nil
}

// saveRendered writes the rendered body of one mail, with its subject, receiver
// and attachments in an HTML comment at the top, to <dir>/<notifier>.html.
func saveRendered(dir string, notifier string, n Notifiers, htmlBody string) error {
	if err := os.MkdirAll(dir, 0o750); err != nil {
		return fmt.Errorf("could not create %s: %w", dir, err)
	}
	header := fmt.Sprintf("<!--\nTo: %s\nSubject: %s\nAttachments: %v\n-->\n", n.email, n.subject, n.attachments)
	path := filepath.Join(dir, notifier+".html")
	if err := os.WriteFile(path, []byte(header+htmlBody), 0o640); err != nil {
		return fmt.Errorf("could not write rendered mail %s: %w", path, err)
	}
	slog.Info("wrote rendered mail", "path", path)
	return nil
}

func renderTemplate(filename string, data TemplateData) (string, error) {
	tmpl, err := template.ParseFS(templateFS, "templates/"+filename)
	if err != nil {
		return "", err
	}
	var buf bytes.Buffer
	if err := tmpl.Execute(&buf, data); err != nil {
		return "", err
	}

	return buf.String(), nil
}

func (mail *Mail) send(subject, message, receiver string, attachments, ccs []string) error {
	m := gomail.NewMsg()

	if err := m.From(mail.from); err != nil {
		return err
	}

	if err := m.To(receiver); err != nil {
		return err
	}

	m.Subject(subject)

	if len(ccs) > 0 {
		if err := m.Cc(ccs...); err != nil {
			return err
		}
	}

	err := m.Bcc(mail.from)
	if err != nil {
		return err
	}

	m.SetBodyString("text/html", message)

	// Enforce that the wanted attachments are files that exists
	if err := attachmentsExists(attachments); err != nil {
		return err
	}

	for _, file := range attachments {
		m.AttachFile(file)
	}

	client, err := gomail.NewClient(mail.smtpHost, gomail.WithPort(mail.smtpPort), gomail.WithSMTPAuth(gomail.SMTPAuthPlain), gomail.WithUsername(mail.email), gomail.WithPassword(mail.password))
	if err != nil {
		return err
	}
	slog.Info("sending mail", "receiver", receiver)
	if dryRun {
		slog.Info("dry run enabled, no mail sent")
		return nil
	}

	if err := client.DialAndSend(m); err != nil {
		return err
	}
	slog.Info("mail sent", "receiver", receiver, "subject", subject)
	return nil
}

func attachmentsExists(attachments []string) error {
	for _, attachment := range attachments {
		info, err := os.Stat(attachment)
		if err != nil {
			if os.IsNotExist(err) {
				return fmt.Errorf("file does not exist: %s", attachment)
			}
			return fmt.Errorf("error checking file %s: %w", attachment, err)
		}

		if info.IsDir() {
			return fmt.Errorf("path is a directory, not a file: %s", attachment)
		}

		if info.Size() == 0 {
			return fmt.Errorf("file is empty: %s", attachment)
		}
	}

	return nil
}
