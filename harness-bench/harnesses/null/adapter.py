import argparse
import json
import os
from pathlib import Path


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--loadgen', required=True)
    parser.add_argument('--config', required=True, type=Path)
    args = parser.parse_args()
    config = json.loads(args.config.read_text())
    os.execv(args.loadgen, [args.loadgen, 'null', '--settle', '--socket', config['socket'],
                            '--url', config['model_url'], '--ca', config['ca_file'],
                            '--work-dir', config['work_dir']])


if __name__ == '__main__':
    main()
