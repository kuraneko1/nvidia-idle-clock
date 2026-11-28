import subprocess
import unittest
from unittest.mock import Mock
import z170_guard_nvidia_smi as g

A = 'GPU-95283591-83a0-dfef-b9ff-e9e601e3d593'
B = 'GPU-450167d4-8564-727d-8a97-232f720b0d23'
FMT = '--format=csv,noheader,nounits'
BUS_A = '00000000:01:00.0'
LOST = '[GPU is lost]'


def done(stdout, rc=0):
    return subprocess.CompletedProcess([], rc, stdout=stdout)


class GuardTests(unittest.TestCase):
    def q(self, line):
        return Mock(return_value=done(line + '\n'))

    def test_uuid_target_and_index_are_rewritten_for_control_and_cleanup(self):
        q = self.q('1, ' + B + ', Tesla PG500-216, 0x1DF010DE')
        for args in (['-i','1','-lgc','135,135'], ['-i','1','-rgc'],
                     ['-i','1','--query-gpu=utilization.gpu,index',FMT,'--loop-ms=200']):
            self.assertEqual(g.guarded_args(args, B, q)[1], B)

    def test_global_enumeration_is_only_unscoped_query(self):
        q = self.q('0, ' + A + ', Tesla V100-PCIE-32GB, 0x1DB610DE')
        args = ['--query-gpu=index,uuid',FMT]
        self.assertEqual(g.guarded_args(args, A, q), args)
        with self.assertRaises(ValueError): g.guarded_args(['-rgc'], A, q)

    def test_refuses_wrong_card_model_pci_or_missing(self):
        for row in ('1, '+ B +', NVIDIA GeForce RTX 3090, 0x1DF010DE',
                    '1, '+ B +', Tesla PG500-216, 0x220410DE',
                    '1, GPU-c355b495-83b9-8b9a-8aec-b9868f6963d7, Tesla PG500-216, 0x1DF010DE', ''):
            with self.assertRaises(ValueError): g.guarded_args(['-i','1','-lgc','135,135'], B, self.q(row))
        with self.assertRaises(ValueError): g.guarded_args(['-i','1','-rgc'], 'GPU-unknown', self.q(''))
        # The scoped lookup fails and the enumeration does not know the card.
        q = Mock(side_effect=[subprocess.CalledProcessError(2, 'nvidia-smi'), done('', 6)])
        with self.assertRaises(ValueError): g.guarded_args(['-i','1','-rgc'], B, q)

    def test_reordered_index_refused_even_when_uuid_exists(self):
        q = self.q('0, '+ B +', Tesla PG500-216, 0x1DF010DE')
        with self.assertRaises(ValueError): g.guarded_args(['-i','1','-rgc'], B, q)
        self.assertEqual(g.guarded_args(['-i','0','-rgc'], B, q)[1], B)

    def test_refuses_multiple_or_ambiguous_selectors(self):
        q = self.q('1, '+ B +', Tesla PG500-216, 0x1DF010DE')
        for a in (['-i','0,1','-rgc'],['-i','1','-i','0','-rgc'],['--id=1','-rgc'],['-i']):
            with self.assertRaises(ValueError): g.guarded_args(a, B, q)


class LostSiblingTests(unittest.TestCase):
    """Xid 79 on z170 (2026-11-23): the PG500-216 fell off the bus, and the
    UUID-scoped identity lookup of the healthy V100 then exited 2."""

    ENUM = ('0, ' + A + ', Tesla V100-PCIE-32GB, 0x1DB610DE, ' + BUS_A + '\n'
            '1, ' + ', '.join([LOST] * 4) + '\n')

    def q(self, enum=None, rc=15):
        return Mock(side_effect=[subprocess.CalledProcessError(2, 'nvidia-smi'),
                                 done(self.ENUM if enum is None else enum, rc)])

    def test_release_goes_through_by_bus_id(self):
        q = self.q()
        self.assertEqual(g.guarded_args(['-i','0','-rgc'], A, q), ['-i', BUS_A, '-rgc'])
        enum_call = q.call_args_list[1][0][0]
        self.assertNotIn('-i', enum_call)
        self.assertNotIn('check', q.call_args_list[1][1])

    def test_release_by_uuid_selector_goes_through(self):
        self.assertEqual(g.guarded_args(['-i',A,'-rgc'], A, self.q()), ['-i', BUS_A, '-rgc'])

    def test_queries_and_the_daemon_enumeration_go_through(self):
        read = ['-i','0','--query-gpu=clocks.gr',FMT]
        self.assertEqual(g.guarded_args(read, A, self.q()), ['-i', BUS_A, '--query-gpu=clocks.gr', FMT])
        stream = ['-i','0','--query-gpu=index,utilization.gpu',FMT,'--loop-ms=200']
        self.assertEqual(g.guarded_args(stream, A, self.q())[1], BUS_A)
        unscoped = ['--query-gpu=index,uuid',FMT]
        self.assertEqual(g.guarded_args(unscoped, A, self.q()), unscoped)

    def test_new_clamps_and_other_changes_stay_refused(self):
        for args in (['-i','0','-lgc','135,135'], ['-i','0','-rgc','-pm','1'],
                     ['-i','0','-pl','150'], ['-i','0','--query-gpu=clocks.gr','-lgc','135,135']):
            with self.assertRaises(ValueError): g.guarded_args(args, A, self.q())

    def test_degraded_identity_still_needs_an_exact_unique_match(self):
        for enum in ('',                                                       # card not listed
                     '0, ' + A + ', Tesla V100-PCIE-32GB, 0x1DB610DE, ' + BUS_A + '\n' * 2 +
                     '2, ' + A + ', Tesla V100-PCIE-32GB, 0x1DB610DE, 00000000:03:00.0\n',  # twice
                     '0, ' + A + ', Tesla PG500-216, 0x1DB610DE, ' + BUS_A + '\n',          # model
                     '0, ' + A + ', Tesla V100-PCIE-32GB, 0x1DF010DE, ' + BUS_A + '\n',     # PCI ID
                     'x, ' + A + ', Tesla V100-PCIE-32GB, 0x1DB610DE, ' + BUS_A + '\n',     # index
                     '0, ' + A + ', Tesla V100-PCIE-32GB, 0x1DB610DE, \n'):                 # no bus
            with self.assertRaises(ValueError): g.guarded_args(['-i','0','-rgc'], A, self.q(enum))

    def test_degraded_identity_keeps_the_index_check(self):
        with self.assertRaises(ValueError): g.guarded_args(['-i','1','-rgc'], A, self.q())

    def test_a_mismatching_scoped_answer_is_not_second_guessed(self):
        q = Mock(side_effect=[done('0, ' + A + ', Tesla PG500-216, 0x1DB610DE\n'), done(self.ENUM)])
        with self.assertRaises(ValueError): g.guarded_args(['-i','0','-rgc'], A, q)
        self.assertEqual(q.call_count, 1)

    def test_a_timeout_is_not_retried(self):
        q = Mock(side_effect=[subprocess.TimeoutExpired('nvidia-smi', 5), done(self.ENUM)])
        with self.assertRaises(subprocess.TimeoutExpired): g.guarded_args(['-i','0','-rgc'], A, q)
        self.assertEqual(q.call_count, 1)


if __name__ == '__main__': unittest.main()
