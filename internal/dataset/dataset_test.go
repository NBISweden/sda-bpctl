package dataset

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/NBISweden/sda-bpctl/internal/models"
)

type mockClient struct {
	UserFiles        []models.FileInfo
	UserDatasetFiles []models.FileInfo
	Response         *http.Response
}

func (m *mockClient) GetUsersDatasetFiles() ([]models.FileInfo, error) {
	return m.UserDatasetFiles, nil
}

func (m *mockClient) PostFileIngest(data []byte) ([]byte, error) {
	response, err := json.Marshal(m.Response)
	if err != nil {
		return nil, err
	}
	return response, nil
}

func (m *mockClient) PostFileAccession(payload []byte) ([]byte, error) {
	response, err := json.Marshal(m.Response)
	if err != nil {
		return nil, err
	}
	return response, nil
}

func (m *mockClient) GetDataset(datasetID string) (*models.DatasetInfo, error) {
	return nil, nil
}

func (m *mockClient) PostDatasetCreate(payload []byte) ([]byte, error) {
	response, err := json.Marshal(m.Response)
	if err != nil {
		return nil, err
	}
	return response, nil
}

func (m *mockClient) GetFilesWithStatus(status string) ([]models.FileInfo, error) {
	return m.UserDatasetFiles, nil
}

func (m *mockClient) WaitForStatus(target int, status string, interval time.Duration, timeout time.Duration) ([]models.FileInfo, error) {
	return nil, nil
}

func newMockClient(userID string, datasetFolder string) *mockClient {
	// data is mocked so that we expect 2 files to be included in the dataset
	mock := &mockClient{
		UserDatasetFiles: []models.FileInfo{
			{InboxPath: fmt.Sprintf("/%s/%s/file1.c4gh", userID, datasetFolder), Status: "verified"},
			{InboxPath: fmt.Sprintf("/%s/%s/file2.c4gh", userID, datasetFolder), Status: "verified"},
		},
		UserFiles: []models.FileInfo{
			{InboxPath: fmt.Sprintf("/%s/%s/file1.c4gh", userID, datasetFolder), Status: "verified"},
			{InboxPath: fmt.Sprintf("/%s/%s/file2.c4gh", userID, datasetFolder), Status: "verified"},
			{InboxPath: fmt.Sprintf("/%s/%s/file3.c4gh", userID, "DATASET_OTHER"), Status: "verified"},
		},
		Response: &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(bytes.NewBufferString("ok"))},
	}
	return mock
}

func TestDataset(t *testing.T) {
	ex, err := os.Executable()
	if err != nil {
		panic(err)
	}

	workingDirectory := filepath.Dir(ex)
	datasetFolder := "DATASET_TEST"
	datasetID := "aa-Dataset-test"
	userID := "testuser"
	expectedNrFiles := 2
	mock := newMockClient(userID, datasetFolder)

	t.Run("Test Dataset", func(t *testing.T) {
		datasetCmd.Flag("data-directory").Value.Set(workingDirectory)
		var files []models.FileInfo
		files, err := mock.GetUsersDatasetFiles()
		if err != nil {
			t.Error(err)
		}

		err = createStableIDsFile(datasetFolder, files)
		if err != nil {
			t.Error(err)
		}

		files, err = mock.GetFilesWithStatus("verified")
		if err != nil {
			t.Error(err)
		}

		nrFiles := len(files)
		if nrFiles != expectedNrFiles {
			t.Logf("recieved %d/%d paths for accessionIDs", nrFiles, expectedNrFiles)
			t.Fail()
		}

		err = createDataset(mock, datasetID, userID, files)
		if err != nil {
			t.Error(err)
		}
	})
}

// setupDatasetCommand points the dataset command at a mock API that lists files,
// and returns the path of the stable IDs file and the dataset/create payloads.
func setupDatasetCommand(t *testing.T, files []models.FileInfo) (stableIDsPath string, created *[]Payload) {
	t.Helper()
	const datasetFolder = "DATASET_TEST"

	created = &[]Payload{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			var payload Payload
			if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
				t.Errorf("could not decode dataset/create payload: %v", err)
			}
			*created = append(*created, payload)
			return
		}
		if err := json.NewEncoder(w).Encode(files); err != nil {
			t.Errorf("could not encode files: %v", err)
		}
	}))
	t.Cleanup(srv.Close)

	// Environment variables take priority over the config file, so set all of
	// them here: the test must never reach an API configured in the shell.
	t.Setenv("CLIENT_API_HOST", srv.URL)
	t.Setenv("CLIENT_ACCESS_TOKEN", "token")
	t.Setenv("SSL_CA_CERT", "")
	t.Setenv("DATASET_FOLDER", datasetFolder)
	t.Setenv("DATASET_ID", "aa-Dataset-test")
	t.Setenv("USER_ID", "testuser")
	t.Setenv("JOB_TIMEOUT", "2")
	t.Setenv("JOB_POLL_RATE", "1")
	t.Setenv("MAIL_SMTP_PORT", "587")

	oldConfigPath, oldDataDirectory, oldDryRun := configPath, DataDirectory, dryRun
	t.Cleanup(func() { configPath, DataDirectory, dryRun = oldConfigPath, oldDataDirectory, oldDryRun })
	dir := t.TempDir()
	configPath, DataDirectory, dryRun = filepath.Join(dir, "no-config.yaml"), dir, false

	return filepath.Join(dir, datasetFolder+"-stableIDs.txt"), created
}

// The stable IDs file is mailed to the uploader, so the standalone dataset
// command must only list the files it adds to the dataset, not PRIVATE,
// LANDING_PAGE or files that are not ready.
func TestDatasetCommand(t *testing.T) {
	files := []models.FileInfo{
		{InboxPath: "DATASET_TEST/IMAGES/file1.c4gh", Status: "ready", AccessionID: "aa-File-1"},
		{InboxPath: "DATASET_TEST/IMAGES/file2.c4gh", Status: "verified"},
		{InboxPath: "DATASET_TEST/PRIVATE/rems.xml.c4gh", Status: "uploaded"},
		{InboxPath: "DATASET_TEST/PRIVATE/organisation.xml.c4gh", Status: "ready", AccessionID: "aa-File-private"},
		{InboxPath: "DATASET_TEST/LANDING_PAGE/landing_page.xml.c4gh", Status: "ready", AccessionID: "aa-File-landing"},
	}

	t.Run("lists only the files added to the dataset", func(t *testing.T) {
		path, created := setupDatasetCommand(t, files)
		if err := datasetCmd.RunE(datasetCmd, nil); err != nil {
			t.Fatal(err)
		}

		got, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		if want := "aa-File-1 DATASET_TEST/IMAGES/file1.c4gh\n"; string(got) != want {
			t.Errorf("stable IDs file:\n%s\nwant:\n%s", got, want)
		}
		if len(*created) != 1 || !slices.Equal((*created)[0].AccessionIDs, []string{"aa-File-1"}) {
			t.Errorf("dataset/create payloads %+v, want one with [aa-File-1]", *created)
		}
	})

	t.Run("dry run changes nothing", func(t *testing.T) {
		path, created := setupDatasetCommand(t, files)
		dryRun = true
		logs := captureLog(t)
		if err := datasetCmd.RunE(datasetCmd, nil); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(logs.String(), "nr_files=1") {
			t.Errorf("dry run should report 1 file, log:\n%s", logs)
		}
		assertNothingCreated(t, path, *created)
	})

	t.Run("fails when no file is ready", func(t *testing.T) {
		path, created := setupDatasetCommand(t, files[1:])
		if err := datasetCmd.RunE(datasetCmd, nil); err == nil {
			t.Error("expected an error")
		}
		assertNothingCreated(t, path, *created)
	})

	// An existing file is never overwritten, but the user has to be told, also
	// when every file is already mapped and the API lists none of them.
	for name, tc := range map[string]struct {
		files   []models.FileInfo
		wantErr bool
	}{
		"keeps an existing stable IDs file":                       {files: files},
		"keeps an existing stable IDs file when no file is ready": {files: nil, wantErr: true},
	} {
		t.Run(name, func(t *testing.T) {
			path, _ := setupDatasetCommand(t, tc.files)
			const existing = "aa-File-0 DATASET_TEST/IMAGES/file0.c4gh\n"
			if err := os.WriteFile(path, []byte(existing), 0o600); err != nil {
				t.Fatal(err)
			}
			logs := captureLog(t)
			if err := datasetCmd.RunE(datasetCmd, nil); (err != nil) != tc.wantErr {
				t.Fatalf("error %v, want error: %v", err, tc.wantErr)
			}
			got, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if string(got) != existing {
				t.Errorf("existing stable IDs file was changed to:\n%s", got)
			}
			if !strings.Contains(logs.String(), "level=WARN") || !strings.Contains(logs.String(), path) {
				t.Errorf("expected a warning about %s, log:\n%s", path, logs)
			}
		})
	}
}

// captureLog returns a buffer that receives everything logged during the test.
func captureLog(t *testing.T) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	old := slog.Default()
	t.Cleanup(func() { slog.SetDefault(old) })
	slog.SetDefault(slog.New(slog.NewTextHandler(&buf, nil)))
	return &buf
}

func assertNothingCreated(t *testing.T, stableIDsPath string, created []Payload) {
	t.Helper()
	if len(created) != 0 {
		t.Errorf("unexpected dataset/create requests: %+v", created)
	}
	if _, err := os.Stat(stableIDsPath); !os.IsNotExist(err) {
		t.Errorf("stable IDs file should not exist, stat error: %v", err)
	}
}
