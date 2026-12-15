// OATS run viewer: lists the runs in the artifact store's index.json.

const STORE = 'https://oats-store.opendronemap.org';

main();

async function main() {
  let index;
  try {
    const response = await fetch(STORE + '/index.json', { cache: 'no-cache' });
    if (!response.ok) {
      throw new Error('index.json returned HTTP ' + response.status);
    }
    index = await response.json();
  } catch (err) {
    document.getElementById('status').textContent = 'Could not load the run list. ' + err.message;
    return;
  }

  const tbody = document.querySelector('#runs tbody');
  for (const run of index.runs) {
    const row = document.createElement('tr');
    const values = [
      run.timestamp,
      run.image,
      (run.odm_git_revision || '').slice(0, 12),
      run.group,
      run.datasets_total,
      run.failed,
    ];
    for (const value of values) {
      const cell = document.createElement('td');
      cell.textContent = value === null || value === undefined ? '' : value;
      row.append(cell);
    }
    tbody.append(row);
  }
}
