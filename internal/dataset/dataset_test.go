package dataset

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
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

// The stable IDs file is mailed to the uploader, so the standalone dataset
// command must only list the files it adds to the dataset, not PRIVATE,
// LANDING_PAGE or files that are not ready.
func TestDatasetCommandStableIDsFile(t *testing.T) {
	const datasetFolder = "DATASET_TEST"

	var created Payload
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			if err := json.NewDecoder(r.Body).Decode(&created); err != nil {
				t.Errorf("could not decode dataset/create payload: %v", err)
			}
			return
		}
		files := []models.FileInfo{
			{InboxPath: datasetFolder + "/IMAGES/file1.c4gh", Status: "ready", AccessionID: "aa-File-1"},
			{InboxPath: datasetFolder + "/IMAGES/file2.c4gh", Status: "verified"},
			{InboxPath: datasetFolder + "/PRIVATE/rems.xml.c4gh", Status: "uploaded"},
			{InboxPath: datasetFolder + "/PRIVATE/organisation.xml.c4gh", Status: "ready", AccessionID: "aa-File-private"},
			{InboxPath: datasetFolder + "/LANDING_PAGE/landing_page.xml.c4gh", Status: "uploaded"},
		}
		if err := json.NewEncoder(w).Encode(files); err != nil {
			t.Errorf("could not encode files: %v", err)
		}
	}))
	defer srv.Close()

	config := fmt.Sprintf("CLIENT_API_HOST: %s\nCLIENT_ACCESS_TOKEN: token\nDATASET_FOLDER: %s\nDATASET_ID: aa-Dataset-test\nUSER_ID: testuser\n", srv.URL, datasetFolder)
	path := filepath.Join(t.TempDir(), "config.yaml")
	if err := os.WriteFile(path, []byte(config), 0o600); err != nil {
		t.Fatal(err)
	}

	oldConfigPath, oldDataDirectory, oldDryRun := configPath, DataDirectory, dryRun
	t.Cleanup(func() { configPath, DataDirectory, dryRun = oldConfigPath, oldDataDirectory, oldDryRun })
	configPath, DataDirectory, dryRun = path, t.TempDir(), false

	if err := datasetCmd.RunE(datasetCmd, nil); err != nil {
		t.Fatal(err)
	}

	got, err := os.ReadFile(filepath.Join(DataDirectory, datasetFolder+"-stableIDs.txt"))
	if err != nil {
		t.Fatal(err)
	}
	want := "aa-File-1 " + datasetFolder + "/IMAGES/file1.c4gh\n"
	if string(got) != want {
		t.Errorf("stable IDs file:\n%s\nwant:\n%s", got, want)
	}
	if len(created.AccessionIDs) != 1 || created.AccessionIDs[0] != "aa-File-1" {
		t.Errorf("dataset created with %v, want [aa-File-1]", created.AccessionIDs)
	}
}
